// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use aes_gcm::{
    Aes256Gcm, KeyInit, Nonce,
    aead::{Aead, Payload},
};
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use hkdf::Hkdf;
use hmac::{Hmac, Mac};
use p256::ecdsa::{Signature, SigningKey, signature::Signer};
use ml_kem::kem::{
    Decapsulate, Decapsulator, Encapsulate, FromSeed, Kem, KeyExport, TryKeyInit,
};
use ml_kem::{MlKem768, Seed as MlKemSeed};
use rand::RngCore;
use sha2::{Digest, Sha256};
use std::fmt;
use std::sync::OnceLock;
use x25519_dalek::{PublicKey, StaticSecret};
use x_wing::{
    DecapsulationKey as XWingDecapsulationKey, EncapsulationKey as XWingEncapsulationKey, XWingKem,
};

pub const PROTOCOL_VERSION: u8 = 0x01;
pub const SEED_SIZE: usize = 20;
pub const ID_SIZE: usize = 16;
pub const KEY_SIZE: usize = 32;
pub const NONCE_SIZE: usize = 12;
pub const TAG_SIZE: usize = 16;
pub const COMMITMENT_SIZE: usize = 13;
pub const FILE_CHUNK_SIZE: usize = 1 << 20;
pub const PAIRING_WINDOW_SECONDS: u64 = 600;
/// An account key is a chain of at most this many 20-byte keys, one per epoch.
pub const KEY_CHAIN_MAX_KEYS: usize = 16;
/// Capability bit of a code that starts pairing 2: the same six digits on both devices, nothing typed.
pub const PAIRING_V2_CAPABILITY: u8 = 0x02;
/// Capability bit of a code that a new device shows for an existing device to scan.
pub const PAIRING_SCANNED_CAPABILITY: u8 = 0x04;
pub const DEVICE_LABEL_MAX_BYTES: usize = 64;
pub const FIXED_RECORD_ID: [u8; ID_SIZE] = [0u8; ID_SIZE];
pub const FIXED_RECORD_ID_HEX: &str = "00000000000000000000000000000000";

const PADDING_STEP: usize = 256;
const PADDING_LINEAR_MAX: usize = 4096;
const CROCKFORD_ALPHABET: &[u8; 32] = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";
const HPKE_PREFIX: &[u8] = b"HPKE-v1";
const KEM_SUITE_ID: [u8; 5] = [b'K', b'E', b'M', 0x00, 0x20];
const HPKE_SUITE_ID: [u8; 10] = [b'H', b'P', b'K', b'E', 0x00, 0x20, 0x00, 0x01, 0x00, 0x02];
const HPKE_MODE_BASE: u8 = 0x00;
const HPKE_MODE_AUTH: u8 = 0x02;
const RECORD_OKM_LEN: usize = KEY_SIZE + NONCE_SIZE;
const XWING_HPKE_SUITE_ID: [u8; 10] = [b'H', b'P', b'K', b'E', 0x64, 0x7a, 0x00, 0x01, 0x00, 0x02];
const CAPABILITY_CLASSICAL: u8 = 0x00;
const CAPABILITY_HYBRID: u8 = 0x01;
const PAIRING_VALID_CAPABILITY_MASK: u8 = 0x07;
const MLKEM_PUBLIC_SIZE: usize = 1184;
const MLKEM_CIPHERTEXT_SIZE: usize = 1088;
const MLKEM_SEED_SIZE: usize = 64;
const XWING_PUBLIC_SIZE: usize = 1216;
const XWING_ENCAP_SIZE: usize = 1120;
const PAIRING_CODE_CHARS: usize = 25;
const CLASSICAL_REQUEST_SIZE: usize = 1 + NONCE_SIZE + KEY_SIZE + TAG_SIZE;
const HYBRID_REQUEST_PLAINTEXT: usize = 4 + KEY_SIZE + 4 + MLKEM_PUBLIC_SIZE;
const HYBRID_REQUEST_SIZE: usize = 1 + NONCE_SIZE + HYBRID_REQUEST_PLAINTEXT + TAG_SIZE;
const SEED_PLAINTEXT_OVERHEAD: usize = 4 + 4 + 8;
const CLASSICAL_SEALED_OVERHEAD: usize = KEY_SIZE + SEED_PLAINTEXT_OVERHEAD + TAG_SIZE;
const HYBRID_SEED_OVERHEAD: usize = SEED_PLAINTEXT_OVERHEAD + TAG_SIZE;
const EXPIRY_SIZE: usize = 8;
const EPOCH_SIZE: usize = 4;
const PAIRING_PLATFORM_MAX_BYTES: usize = 32;
const PAIRING_HELLO_FIELDS: usize = 6;
/// A hello to a code that the new device made: the six fields plus the new device's 16 random bytes.
const PAIRING_SCANNED_HELLO_FIELDS: usize = 7;
const PAIRING_CHECK_BYTES: usize = 4;
const PAIRING_CHECK_MODULUS: u32 = 1_000_000;
const PAIRING_CHECK_DIGITS: usize = 6;
const MAX_KEY_WRAP_BYTES: usize = 512;
const HYBRID_OKM_LEN: usize = KEY_SIZE + NONCE_SIZE;
const PAIRING_EXPORTER_CONTEXT: &[u8] = b"yank-sync/1/pairing-pq";

const INBOX_TEXT_LIMIT: usize = 1 << 20;
const INBOX_TITLE_LIMIT: usize = 1024;
const INBOX_SENDER_LIMIT: usize = 256;
const INBOX_ATTACHMENT_LIMIT: usize = 32;
/// A page saved from the inbox carries at most its readable text.
const INBOX_PAGE_ATTACHMENT_LIMIT: usize = 1;

type HmacSha256 = Hmac<Sha256>;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CryptoError {
    InvalidLength,
    InvalidVersion,
    InvalidPadding,
    InvalidCodeCharacter,
    InvalidCodeLength,
    InvalidCodeCheck,
    InvalidAddress,
    InvalidKey,
    DecryptionFailed,
    HashMismatch,
    PairingExpired,
    CommitmentMismatch,
    InvalidFrame,
    InboxNeedsAnotherDevice,
    UnsupportedCapability,
    ScannedCode,
    InvalidHello,
    InvalidAck,
    InvalidKeyWrap,
}

impl fmt::Display for CryptoError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let msg = match self {
            Self::InvalidLength => "invalid cryptographic input length",
            Self::InvalidVersion => "unsupported protocol version",
            Self::InvalidPadding => "invalid record padding",
            Self::InvalidCodeCharacter => "unrecognized character in code",
            Self::InvalidCodeLength => "wrong number of characters in code",
            Self::InvalidCodeCheck => "code check group did not match",
            Self::InvalidAddress => {
                "server address must be https://host[:port] or http://localhost[:port]"
            }
            Self::InvalidKey => "invalid X25519 key or shared secret",
            Self::DecryptionFailed => "could not authenticate or decrypt payload",
            Self::HashMismatch => "decrypted file hash did not match descriptor",
            Self::PairingExpired => "pairing session expired",
            Self::CommitmentMismatch => "sender key did not match pairing code",
            Self::InvalidFrame => "malformed framed payload",
            Self::InboxNeedsAnotherDevice => "another device can import this inbox item",
            Self::UnsupportedCapability => "this code cannot be used on this device",
            Self::ScannedCode => "Scan this code with Yank on a device that is already set up.",
            Self::InvalidHello => "the other device sent an invalid request",
            Self::InvalidAck => "the other device did not prove it holds the code",
            Self::InvalidKeyWrap => "the new account key could not be checked",
        };
        f.write_str(msg)
    }
}

impl std::error::Error for CryptoError {}

#[derive(Clone, PartialEq, Eq)]
pub struct AccountKeys {
    /// The first key of the chain: the recovery key of an account that never changed its key.
    pub seed: [u8; SEED_SIZE],
    /// The whole key chain, oldest key first: 20 to 320 bytes.
    pub chain: Vec<u8>,
    pub account_id: [u8; ID_SIZE],
    pub authority_key: [u8; KEY_SIZE],
    pub data_key: [u8; KEY_SIZE],
    pub inbox_key: [u8; KEY_SIZE],
    pub xwing_seed: [u8; KEY_SIZE],
    /// Seals the alerts sent to phones. It comes from the first key of the chain and never leaves the devices.
    pub push_key: [u8; KEY_SIZE],
    /// The data keys of earlier epochs, newest first. They still open the records written under them.
    pub retired_data_keys: Vec<[u8; KEY_SIZE]>,
}

impl fmt::Debug for AccountKeys {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("AccountKeys")
            .field("account_id", &self.account_id)
            .finish_non_exhaustive()
    }
}

impl AccountKeys {
    /// Every data key, newest first.
    pub fn data_keys(&self) -> impl Iterator<Item = &[u8; KEY_SIZE]> {
        std::iter::once(&self.data_key).chain(self.retired_data_keys.iter())
    }

    pub fn account_header(&self) -> String {
        hex::encode(self.account_id)
    }

    pub fn authority_public_key(&self) -> [u8; KEY_SIZE] {
        x25519_public_from_private(&self.authority_key)
    }

    pub fn inbox_public_key(&self) -> [u8; KEY_SIZE] {
        x25519_public_from_private(&self.inbox_key)
    }

    pub fn inbox_key_record(&self) -> Result<Vec<u8>, CryptoError> {
        encode_inbox_key_record(self)
    }
}

/// P-256 device key used only for DPoP proofs. Linux keeps the scalar in the keyring.
#[derive(Clone)]
pub struct DeviceSigningKey {
    key: SigningKey,
}

impl fmt::Debug for DeviceSigningKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("DeviceSigningKey")
    }
}

impl DeviceSigningKey {
    pub fn generate() -> Self {
        Self {
            key: SigningKey::random(&mut rand::thread_rng()),
        }
    }

    pub fn from_bytes(bytes: &[u8]) -> Result<Self, CryptoError> {
        let key = SigningKey::from_slice(bytes).map_err(|_| CryptoError::InvalidKey)?;
        Ok(Self { key })
    }

    pub fn to_bytes(&self) -> [u8; KEY_SIZE] {
        let raw = self.key.to_bytes();
        let mut out = [0u8; KEY_SIZE];
        out.copy_from_slice(&raw);
        out
    }

    pub fn coordinates(&self) -> Result<([u8; KEY_SIZE], [u8; KEY_SIZE]), CryptoError> {
        let point = self.key.verifying_key().to_encoded_point(false);
        let x = point.x().ok_or(CryptoError::InvalidKey)?;
        let y = point.y().ok_or(CryptoError::InvalidKey)?;
        if x.len() != KEY_SIZE || y.len() != KEY_SIZE {
            return Err(CryptoError::InvalidKey);
        }
        let mut x_out = [0u8; KEY_SIZE];
        let mut y_out = [0u8; KEY_SIZE];
        x_out.copy_from_slice(x);
        y_out.copy_from_slice(y);
        Ok((x_out, y_out))
    }

    pub fn thumbprint(&self) -> Result<[u8; KEY_SIZE], CryptoError> {
        let (x, y) = self.coordinates()?;
        Ok(jwk_thumbprint(&x, &y))
    }

    pub fn sign(&self, message: &[u8]) -> Result<[u8; 64], CryptoError> {
        let signature: Signature = self.key.try_sign(message).map_err(|_| CryptoError::InvalidKey)?;
        let raw = signature.to_bytes();
        if raw.len() != 64 {
            return Err(CryptoError::InvalidLength);
        }
        let mut out = [0u8; 64];
        out.copy_from_slice(&raw);
        Ok(out)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SealedRecord {
    pub write_salt: [u8; KEY_SIZE],
    pub ciphertext: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct FileDescriptor {
    pub id: String,
    pub key: String,
    pub length: usize,
    pub chunks: usize,
    pub sha256: String,
}

#[derive(Clone, PartialEq, Eq)]
pub struct PairingKeys {
    pub pairing_id: [u8; ID_SIZE],
    pub request_key: [u8; KEY_SIZE],
    pub response_key: [u8; KEY_SIZE],
    pub ack_key: [u8; KEY_SIZE],
}

impl fmt::Debug for PairingKeys {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("PairingKeys").finish_non_exhaustive()
    }
}

#[derive(Clone)]
pub struct PairingOffer {
    pub sender_private: [u8; KEY_SIZE],
    pub sender_public: [u8; KEY_SIZE],
    pub random: [u8; ID_SIZE],
    pub capability: u8,
    pub commitment: [u8; COMMITMENT_SIZE],
    pub pairing_code: String,
    pub keys: PairingKeys,
    pub server_address: String,
    pub expires: u64,
}

impl fmt::Debug for PairingOffer {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("PairingOffer")
            .field("sender_public", &self.sender_public)
            .field("capability", &self.capability)
            .field("keys", &self.keys)
            .field("server_address", &self.server_address)
            .field("expires", &self.expires)
            .finish_non_exhaustive()
    }
}

impl PairingOffer {
    pub fn compact_pairing_code(&self) -> String {
        self.pairing_code.replace('-', "")
    }

    /// True for a code that starts pairing 2: nothing is typed, and the six digits are compared.
    pub fn is_pairing2(&self) -> bool {
        is_pairing2(self.capability)
    }

    /// True for an offer made from a code that the new device shows: nothing is shown here, the new device is scanned.
    pub fn is_scanned(&self) -> bool {
        is_scanned_code(self.capability)
    }
}

pub fn is_pairing2(capability: u8) -> bool {
    capability & PAIRING_V2_CAPABILITY != 0
}

fn is_scanned_code(capability: u8) -> bool {
    capability & PAIRING_SCANNED_CAPABILITY != 0
}

fn is_hybrid(capability: u8) -> bool {
    capability & CAPABILITY_HYBRID != 0
}

/// Only the ML-KEM, pairing 2 and scanned-code bits are known, and the scanned-code bit needs the pairing 2 bit.
fn require_pairing_capability(capability: u8) -> Result<(), CryptoError> {
    if capability & !PAIRING_VALID_CAPABILITY_MASK != 0
        || (is_scanned_code(capability) && !is_pairing2(capability))
    {
        return Err(CryptoError::UnsupportedCapability);
    }
    Ok(())
}

#[derive(Clone)]
pub struct PairingRequestState {
    pub recipient_private: [u8; KEY_SIZE],
    pub recipient_public: [u8; KEY_SIZE],
    pub capability: u8,
    pub mlkem_seed: Vec<u8>,
    pub mlkem_public: Vec<u8>,
    pub commitment: [u8; COMMITMENT_SIZE],
    pub keys: PairingKeys,
    pub message: Vec<u8>,
    pub request_hash: [u8; KEY_SIZE],
    pub confirmation: String,
    pub server_address: String,
    pub expires: u64,
}

impl fmt::Debug for PairingRequestState {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("PairingRequestState")
            .field("recipient_public", &self.recipient_public)
            .field("capability", &self.capability)
            .field("mlkem_public", &self.mlkem_public)
            .field("keys", &self.keys)
            .field("request_hash", &self.request_hash)
            .field("confirmation", &self.confirmation)
            .field("server_address", &self.server_address)
            .field("expires", &self.expires)
            .finish_non_exhaustive()
    }
}

/// A device that answered a pairing code: the person picks one of these to add.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PairingHello {
    pub request_hash: [u8; KEY_SIZE],
    pub public_key: [u8; KEY_SIZE],
    pub mlkem_public: Vec<u8>,
    pub thumbprint: [u8; KEY_SIZE],
    pub wrap_key: [u8; KEY_SIZE],
    pub name: String,
    pub platform: String,
}

/// The host's answer to the hello the person picked, and the six digits it shows beside it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PairingAck {
    pub message: Vec<u8>,
    pub digits: String,
}

struct PairingProof {
    mac: [u8; KEY_SIZE],
    digits: String,
}

/// The long-term X25519 key pair of one device. Only the public key leaves the device.
#[derive(Clone)]
pub struct DeviceWrapKeys {
    pub private_key: [u8; KEY_SIZE],
    pub public_key: [u8; KEY_SIZE],
}

impl fmt::Debug for DeviceWrapKeys {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("DeviceWrapKeys")
            .field("public_key", &self.public_key)
            .finish_non_exhaustive()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OpenedPairingRequest {
    pub recipient_public: [u8; KEY_SIZE],
    pub mlkem_public: Vec<u8>,
    pub request_hash: [u8; KEY_SIZE],
    pub confirmation: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SealedShare {
    pub id_hex: String,
    pub key_fragment: String,
    pub ciphertext: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct SharePayload {
    pub v: u8,
    pub kind: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mime: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub data: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InboxAttachment {
    pub name: String,
    pub mime: String,
    pub data: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InboxPlaintext {
    /// What the sender asked for beyond a clip, when this build knows it.
    pub save: Option<InboxSave>,
    pub text: String,
    pub title: Option<String>,
    pub sender: Option<String>,
    pub source: String,
    pub kind: String,
    pub received_at: i64,
    pub attachments: Vec<InboxAttachment>,
}

/// What a sealed inbox item asks to become in Saved, instead of a clip.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InboxSave {
    /// `text` is the page's address, `title` its title, and an attachment may hold its readable text.
    Page,
    /// `text` is the text of a note.
    Note,
}

#[derive(serde::Deserialize)]
struct RawInboxAttachment {
    name: String,
    mime: String,
    data: String,
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawInboxBody {
    v: u8,
    text: String,
    #[serde(default)]
    title: Option<String>,
    #[serde(default)]
    sender: Option<String>,
    #[serde(default)]
    source: String,
    #[serde(default)]
    kind: String,
    #[serde(rename = "receivedAt")]
    received_at: i64,
    #[serde(default)]
    attachments: Option<Vec<RawInboxAttachment>>,
    #[serde(default)]
    save: Option<String>,
}

pub fn random_bytes<const N: usize>() -> [u8; N] {
    let mut out = [0u8; N];
    rand::thread_rng().fill_bytes(&mut out);
    out
}

/// Normalizes a server address to `scheme://host:port`, with IPv6 in RFC 5952 form.
pub fn normalize_server_address(input: &str) -> Result<String, CryptoError> {
    let trimmed = input.trim();
    let owned;
    let with_scheme = if trimmed.contains("://") {
        trimmed
    } else {
        owned = format!("https://{trimmed}");
        owned.as_str()
    };
    let (raw_scheme, raw_authority) = with_scheme
        .split_once("://")
        .ok_or(CryptoError::InvalidAddress)?;
    let scheme = raw_scheme.to_ascii_lowercase();
    if scheme != "https" && scheme != "http" {
        return Err(CryptoError::InvalidAddress);
    }
    let authority = raw_authority.strip_suffix('/').unwrap_or(raw_authority);
    if authority.is_empty()
        || authority
            .chars()
            .any(|c| c.is_whitespace() || c.is_control() || matches!(c, '/' | '?' | '#' | '@' | '%' | '\\'))
    {
        return Err(CryptoError::InvalidAddress);
    }

    let (host, loopback, port_text) = if let Some(rest) = authority.strip_prefix('[') {
        let end = rest.find(']').ok_or(CryptoError::InvalidAddress)?;
        let literal = &rest[..end];
        let groups = parse_ipv6_groups(literal).ok_or(CryptoError::InvalidAddress)?;
        let host = format!("[{}]", format_rfc5952(&groups));
        let loopback = groups == [0, 0, 0, 0, 0, 0, 0, 1];
        (host, loopback, &rest[end + 1..])
    } else {
        let (raw_host, port_text) = match authority.find(':') {
            Some(idx) => (&authority[..idx], &authority[idx..]),
            None => (authority, ""),
        };
        let host = raw_host.to_ascii_lowercase();
        if !is_dns_host(&host) {
            return Err(CryptoError::InvalidAddress);
        }
        let loopback = host == "localhost"
            || parse_strict_ipv4(&host)
                .map(|octets| octets[0] == 127)
                .unwrap_or(false);
        (host, loopback, port_text)
    };

    let port: u16 = if port_text.is_empty() {
        if scheme == "https" { 443 } else { 80 }
    } else {
        let digits = port_text
            .strip_prefix(':')
            .ok_or(CryptoError::InvalidAddress)?;
        if digits.is_empty() || !digits.bytes().all(|b| b.is_ascii_digit()) {
            return Err(CryptoError::InvalidAddress);
        }
        let parsed: u16 = digits.parse().map_err(|_| CryptoError::InvalidAddress)?;
        if parsed == 0 {
            return Err(CryptoError::InvalidAddress);
        }
        parsed
    };

    if scheme != "https" && !loopback {
        return Err(CryptoError::InvalidAddress);
    }
    Ok(format!("{scheme}://{host}:{port}"))
}

fn is_dns_host(host: &str) -> bool {
    let name = host.strip_suffix('.').unwrap_or(host);
    if name.is_empty() || name.len() > 253 {
        return false;
    }
    name.split('.').all(|label| {
        (1..=63).contains(&label.len())
            && !label.starts_with('-')
            && !label.ends_with('-')
            && label
                .bytes()
                .all(|b| matches!(b, b'a'..=b'z' | b'0'..=b'9' | b'-'))
    })
}

fn parse_strict_ipv4(host: &str) -> Option<[u8; 4]> {
    let parts: Vec<&str> = host.split('.').collect();
    if parts.len() != 4 {
        return None;
    }
    let mut out = [0u8; 4];
    for (idx, part) in parts.into_iter().enumerate() {
        let val: u8 = part.parse().ok()?;
        if val.to_string() != part {
            return None;
        }
        out[idx] = val;
    }
    Some(out)
}

fn format_rfc5952(groups: &[u16; 8]) -> String {
    let mut best_start = 0usize;
    let mut best_len = 0usize;
    let mut index = 0usize;
    while index < groups.len() {
        if groups[index] != 0 {
            index += 1;
            continue;
        }
        let start = index;
        while index < groups.len() && groups[index] == 0 {
            index += 1;
        }
        let len = index - start;
        if len > best_len {
            best_start = start;
            best_len = len;
        }
    }

    if best_len < 2 {
        return groups
            .iter()
            .map(|group| format!("{group:x}"))
            .collect::<Vec<_>>()
            .join(":");
    }

    let head = groups[..best_start]
        .iter()
        .map(|group| format!("{group:x}"))
        .collect::<Vec<_>>()
        .join(":");
    let tail = groups[best_start + best_len..]
        .iter()
        .map(|group| format!("{group:x}"))
        .collect::<Vec<_>>()
        .join(":");
    if head.is_empty() && tail.is_empty() {
        "::".to_string()
    } else if head.is_empty() {
        format!("::{tail}")
    } else if tail.is_empty() {
        format!("{head}::")
    } else {
        format!("{head}::{tail}")
    }
}

fn parse_ipv6_groups(literal: &str) -> Option<[u16; 8]> {
    if literal.is_empty() {
        return None;
    }
    let halves: Vec<&str> = literal.split("::").collect();
    if halves.len() > 2 {
        return None;
    }
    let left = parse_ipv6_half(halves[0], halves.len() == 1)?;
    if halves.len() == 1 {
        return left.try_into().ok();
    }
    let right = parse_ipv6_half(halves[1], true)?;
    if left.len() + right.len() >= 8 {
        return None;
    }
    let mut out = Vec::with_capacity(8);
    out.extend_from_slice(&left);
    out.resize(8 - right.len(), 0);
    out.extend_from_slice(&right);
    out.try_into().ok()
}

fn parse_ipv6_half(half: &str, trailing_ipv4: bool) -> Option<Vec<u16>> {
    if half.is_empty() {
        return Some(Vec::new());
    }
    let parts: Vec<&str> = half.split(':').collect();
    let mut groups = Vec::with_capacity(parts.len());
    for (idx, part) in parts.iter().enumerate() {
        if trailing_ipv4 && idx + 1 == parts.len() && let Some(ipv4) = parse_strict_ipv4(part) {
            groups.push((u16::from(ipv4[0]) << 8) | u16::from(ipv4[1]));
            groups.push((u16::from(ipv4[2]) << 8) | u16::from(ipv4[3]));
            continue;
        }
        if !(1..=4).contains(&part.len()) || !part.bytes().all(|b| b.is_ascii_hexdigit()) {
            return None;
        }
        groups.push(u16::from_str_radix(part, 16).ok()?);
    }
    Some(groups)
}

pub fn frame(fields: &[&[u8]]) -> Vec<u8> {
    let total: usize = fields.iter().map(|f| 4 + f.len()).sum();
    let mut out = Vec::with_capacity(total);
    for field in fields {
        out.extend_from_slice(&(field.len() as u32).to_be_bytes());
        out.extend_from_slice(field);
    }
    out
}

fn unframe(data: &[u8], expected_lengths: &[usize]) -> Result<Vec<Vec<u8>>, CryptoError> {
    let mut offset = 0usize;
    let mut parts = Vec::with_capacity(expected_lengths.len());
    for &expected in expected_lengths {
        if offset + 4 > data.len() {
            return Err(CryptoError::InvalidFrame);
        }
        let len = u32::from_be_bytes([
            data[offset],
            data[offset + 1],
            data[offset + 2],
            data[offset + 3],
        ]) as usize;
        offset += 4;
        if len != expected || offset + len > data.len() {
            return Err(CryptoError::InvalidFrame);
        }
        parts.push(data[offset..offset + len].to_vec());
        offset += len;
    }
    if offset != data.len() {
        return Err(CryptoError::InvalidFrame);
    }
    Ok(parts)
}

/// Splits `count` length-prefixed fields of any size and refuses anything left over.
fn read_frame(data: &[u8], count: usize) -> Result<Vec<Vec<u8>>, CryptoError> {
    let mut offset = 0usize;
    let mut parts = Vec::with_capacity(count);
    for _ in 0..count {
        let length_end = offset.checked_add(4).filter(|end| *end <= data.len());
        let Some(length_end) = length_end else {
            return Err(CryptoError::InvalidFrame);
        };
        let len = u32::from_be_bytes([data[offset], data[offset + 1], data[offset + 2], data[offset + 3]])
            as usize;
        let field_end = length_end.checked_add(len).filter(|end| *end <= data.len());
        let Some(field_end) = field_end else {
            return Err(CryptoError::InvalidFrame);
        };
        parts.push(data[length_end..field_end].to_vec());
        offset = field_end;
    }
    if offset != data.len() {
        return Err(CryptoError::InvalidFrame);
    }
    Ok(parts)
}

pub fn sha256(data: &[u8]) -> [u8; KEY_SIZE] {
    let digest = Sha256::digest(data);
    let mut out = [0u8; KEY_SIZE];
    out.copy_from_slice(&digest);
    out
}

pub fn inbox_attachment_id(item_id: &[u8; ID_SIZE], index: usize) -> [u8; ID_SIZE] {
    let idx_bytes = (index as u64).to_be_bytes();
    let digest = sha256(&frame(&[b"yank-sync/1/inbox-attachment", item_id, &idx_bytes]));
    let mut out = [0u8; ID_SIZE];
    out.copy_from_slice(&digest[..ID_SIZE]);
    out
}

fn wipe(bytes: &mut [u8]) {
    for byte in bytes.iter_mut() {
        unsafe { std::ptr::write_volatile(byte, 0) };
    }
    std::sync::atomic::compiler_fence(std::sync::atomic::Ordering::SeqCst);
}

struct Wiped<T: AsMut<[u8]>>(T);

impl<T: AsMut<[u8]>> Drop for Wiped<T> {
    fn drop(&mut self) {
        wipe(self.0.as_mut());
    }
}

impl<T: AsMut<[u8]>> std::ops::Deref for Wiped<T> {
    type Target = T;
    fn deref(&self) -> &T {
        &self.0
    }
}

impl<T: AsMut<[u8]>> std::ops::DerefMut for Wiped<T> {
    fn deref_mut(&mut self) -> &mut T {
        &mut self.0
    }
}

fn hkdf_extract(salt: &[u8], ikm: &[u8]) -> [u8; KEY_SIZE] {
    let (prk, _) = Hkdf::<Sha256>::extract(Some(salt), ikm);
    let mut out = [0u8; KEY_SIZE];
    out.copy_from_slice(&prk);
    out
}

fn hkdf_expand(prk: &[u8; KEY_SIZE], info: &[u8], len: usize) -> Result<Vec<u8>, CryptoError> {
    let hk = Hkdf::<Sha256>::from_prk(prk).map_err(|_| CryptoError::InvalidLength)?;
    let mut out = vec![0u8; len];
    hk.expand(info, &mut out)
        .map_err(|_| CryptoError::InvalidLength)?;
    Ok(out)
}

fn hkdf_derive(salt: &[u8], ikm: &[u8], info: &[u8], len: usize) -> Result<Vec<u8>, CryptoError> {
    let prk = hkdf_extract(salt, ikm);
    hkdf_expand(&prk, info, len)
}

fn aes_gcm_seal(
    key: &[u8; KEY_SIZE],
    nonce: &[u8; NONCE_SIZE],
    plaintext: &[u8],
    aad: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    let cipher = Aes256Gcm::new_from_slice(key).map_err(|_| CryptoError::InvalidLength)?;
    cipher
        .encrypt(Nonce::from_slice(nonce), Payload { msg: plaintext, aad })
        .map_err(|_| CryptoError::DecryptionFailed)
}

fn aes_gcm_open(
    key: &[u8; KEY_SIZE],
    nonce: &[u8; NONCE_SIZE],
    ciphertext: &[u8],
    aad: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    let cipher = Aes256Gcm::new_from_slice(key).map_err(|_| CryptoError::InvalidLength)?;
    cipher
        .decrypt(Nonce::from_slice(nonce), Payload { msg: ciphertext, aad })
        .map_err(|_| CryptoError::DecryptionFailed)
}

fn x25519_public_from_private(private_bytes: &[u8; KEY_SIZE]) -> [u8; KEY_SIZE] {
    let secret = StaticSecret::from(*private_bytes);
    *PublicKey::from(&secret).as_bytes()
}

fn x25519_shared_secret(
    private_bytes: &[u8; KEY_SIZE],
    peer_public_bytes: &[u8; KEY_SIZE],
) -> Result<[u8; KEY_SIZE], CryptoError> {
    let secret = StaticSecret::from(*private_bytes);
    let peer = PublicKey::from(*peer_public_bytes);
    let shared = secret.diffie_hellman(&peer);
    let bytes = *shared.as_bytes();
    if bytes.iter().all(|&b| b == 0) {
        return Err(CryptoError::InvalidKey);
    }
    Ok(bytes)
}

/// The chain after one more rotation. A full chain keeps its first key and drops the one after it.
pub fn chain_after(chain: &[u8], new_key: &[u8; SEED_SIZE]) -> Result<Vec<u8>, CryptoError> {
    if !is_key_chain_size(chain.len()) {
        return Err(CryptoError::InvalidLength);
    }
    let mut next = chain.to_vec();
    if next.len() >= SEED_SIZE * KEY_CHAIN_MAX_KEYS {
        next.drain(SEED_SIZE..SEED_SIZE * 2);
    }
    next.extend_from_slice(new_key);
    Ok(next)
}

pub fn is_key_chain_size(len: usize) -> bool {
    (SEED_SIZE..=SEED_SIZE * KEY_CHAIN_MAX_KEYS).contains(&len) && len % SEED_SIZE == 0
}

/// Derives the keys of a key chain. The account id, inbox key and X-Wing seed stay with the first key; the
/// authority key and the data key follow the last one. A chain of one key behaves as a single seed always did.
pub fn derive_account_keys(chain: &[u8]) -> Result<AccountKeys, CryptoError> {
    if !is_key_chain_size(chain.len()) {
        return Err(CryptoError::InvalidLength);
    }
    let links: Vec<&[u8]> = chain.chunks_exact(SEED_SIZE).collect();
    let mut keys = derive_seed_keys(links[0])?;
    keys.chain = chain.to_vec();
    if let Some((last, earlier)) = links.split_last().filter(|(_, earlier)| !earlier.is_empty()) {
        let newest = derive_seed_keys(last)?;
        keys.authority_key = newest.authority_key;
        keys.data_key = newest.data_key;
        for link in earlier.iter().rev() {
            keys.retired_data_keys.push(derive_seed_keys(link)?.data_key);
        }
    }
    Ok(keys)
}

fn derive_seed_keys(seed: &[u8]) -> Result<AccountKeys, CryptoError> {
    let prk = hkdf_extract(b"yank-sync/1/seed", seed);
    let account_id_vec = hkdf_expand(&prk, &frame(&[b"yank-sync/1/account-id"]), ID_SIZE)?;
    let authority_key_vec = hkdf_expand(&prk, &frame(&[b"yank-sync/1/authority-key"]), KEY_SIZE)?;
    let data_key_vec = hkdf_expand(&prk, &frame(&[b"yank-sync/1/data-key"]), KEY_SIZE)?;
    let inbox_key_vec = hkdf_expand(&prk, &frame(&[b"yank-sync/1/inbox-key"]), KEY_SIZE)?;
    let xwing_seed_vec = hkdf_expand(&prk, &frame(&[b"yank-sync/1/inbox-xwing-seed"]), KEY_SIZE)?;
    let push_key_vec = hkdf_expand(&prk, &frame(&[b"yank-sync/1/push-key"]), KEY_SIZE)?;

    Ok(AccountKeys {
        seed: slice_to_array(seed)?,
        chain: seed.to_vec(),
        account_id: slice_to_array(&account_id_vec)?,
        authority_key: slice_to_array(&authority_key_vec)?,
        data_key: slice_to_array(&data_key_vec)?,
        inbox_key: slice_to_array(&inbox_key_vec)?,
        xwing_seed: slice_to_array(&xwing_seed_vec)?,
        push_key: slice_to_array(&push_key_vec)?,
        retired_data_keys: Vec::new(),
    })
}

pub fn jwk_thumbprint(x: &[u8; KEY_SIZE], y: &[u8; KEY_SIZE]) -> [u8; KEY_SIZE] {
    sha256(p256_jwk(x, y).as_bytes())
}

pub fn authority_proof(
    authority_key: &[u8; KEY_SIZE],
    server_public: &[u8; KEY_SIZE],
    account_id: &[u8; ID_SIZE],
    challenge_id: &[u8; ID_SIZE],
    jkt: &[u8; KEY_SIZE],
    server_address: &[u8],
) -> Result<[u8; KEY_SIZE], CryptoError> {
    if server_address.is_empty() {
        return Err(CryptoError::InvalidLength);
    }
    let shared = x25519_shared_secret(authority_key, server_public)?;
    let prk = hkdf_extract(b"yank-sync/1/authority-proof", &shared);
    let proof_key = hkdf_expand(&prk, &frame(&[b"yank-sync/1/authority-proof-key"]), KEY_SIZE)?;
    let input = frame(&[
        b"yank-sync/1/authority-proof",
        account_id,
        challenge_id,
        jkt,
        server_address,
    ]);
    hmac_sha256(&proof_key, &input)
}

pub fn access_token_ath(token: &str) -> Result<String, CryptoError> {
    if token.is_empty() || !token.bytes().all(|byte| (0x21..=0x7e).contains(&byte)) {
        return Err(CryptoError::InvalidLength);
    }
    Ok(URL_SAFE_NO_PAD.encode(sha256(token.as_bytes())))
}

const DPOP_HEADER_LIMIT: usize = 8 * 1024;

pub fn dpop_proof(
    key: &DeviceSigningKey,
    method: &str,
    htu: &str,
    iat: u64,
    access_token: Option<&str>,
    nonce: Option<&str>,
) -> Result<String, CryptoError> {
    if method.is_empty() || !method.bytes().all(|byte| byte.is_ascii_uppercase()) {
        return Err(CryptoError::InvalidLength);
    }
    require_json_text(htu)?;
    if let Some(token) = access_token {
        let _ = access_token_ath(token)?;
    }
    if let Some(value) = nonce {
        require_json_text(value)?;
    }
    let (x, y) = key.coordinates()?;
    let jti = URL_SAFE_NO_PAD.encode(random_bytes::<ID_SIZE>());
    if jti.len() > 64 {
        return Err(CryptoError::InvalidLength);
    }
    let jwk = p256_jwk(&x, &y);
    let header = format!("{{\"typ\":\"dpop+jwt\",\"alg\":\"ES256\",\"jwk\":{jwk}}}");
    let mut payload = format!(
        "{{\"jti\":\"{jti}\",\"htm\":\"{method}\",\"htu\":\"{htu}\",\"iat\":{iat}"
    );
    if let Some(token) = access_token {
        let ath = access_token_ath(token)?;
        payload.push_str(",\"ath\":\"");
        payload.push_str(&ath);
        payload.push('"');
    }
    if let Some(value) = nonce {
        payload.push_str(",\"nonce\":\"");
        payload.push_str(value);
        payload.push('"');
    }
    payload.push('}');
    let signing_input = format!(
        "{}.{}",
        URL_SAFE_NO_PAD.encode(header.as_bytes()),
        URL_SAFE_NO_PAD.encode(payload.as_bytes())
    );
    let signature = key.sign(signing_input.as_bytes())?;
    let compact = format!("{signing_input}.{}", URL_SAFE_NO_PAD.encode(signature));
    if compact.len() > DPOP_HEADER_LIMIT {
        return Err(CryptoError::InvalidLength);
    }
    Ok(compact)
}

fn p256_jwk(x: &[u8; KEY_SIZE], y: &[u8; KEY_SIZE]) -> String {
    format!(
        "{{\"crv\":\"P-256\",\"kty\":\"EC\",\"x\":\"{}\",\"y\":\"{}\"}}",
        URL_SAFE_NO_PAD.encode(x),
        URL_SAFE_NO_PAD.encode(y)
    )
}

fn require_json_text(text: &str) -> Result<(), CryptoError> {
    if text.is_empty()
        || text.bytes().any(|byte| byte < 0x20 || byte == b'"' || byte == b'\\' || byte == 0x7f)
    {
        return Err(CryptoError::InvalidLength);
    }
    Ok(())
}

fn hmac_sha256(key: &[u8], message: &[u8]) -> Result<[u8; KEY_SIZE], CryptoError> {
    let mut mac = <HmacSha256 as Mac>::new_from_slice(key).map_err(|_| CryptoError::InvalidKey)?;
    mac.update(message);
    let result = mac.finalize().into_bytes();
    let mut out = [0u8; KEY_SIZE];
    out.copy_from_slice(&result);
    Ok(out)
}

const LAN_KEY_INFO: &[u8] = b"yank-lan-v1";
const LAN_ACK_LABEL: &[u8] = b"ack";
const LAN_TAG_BYTES: usize = 16;
pub const LAN_WINDOW_SECONDS: u64 = 600;

pub fn lan_key(data_key: &[u8; KEY_SIZE], computer_id: &[u8; ID_SIZE]) -> Result<[u8; KEY_SIZE], CryptoError> {
    let mut info = Vec::with_capacity(LAN_KEY_INFO.len() + ID_SIZE);
    info.extend_from_slice(LAN_KEY_INFO);
    info.extend_from_slice(computer_id);
    let okm = hkdf_derive(&[], data_key, &info, KEY_SIZE)?;
    slice_to_array(&okm)
}

pub fn lan_window(unix_seconds: u64) -> u64 {
    unix_seconds / LAN_WINDOW_SECONDS
}

pub fn lan_discovery_tag(lan_key: &[u8; KEY_SIZE], window: u64) -> Result<[u8; LAN_TAG_BYTES], CryptoError> {
    let mac = hmac_sha256(lan_key, &window.to_be_bytes())?;
    slice_to_array(&mac[..LAN_TAG_BYTES])
}

pub fn lan_ack(lan_key: &[u8; KEY_SIZE], record_id: &[u8; ID_SIZE]) -> Result<[u8; KEY_SIZE], CryptoError> {
    let mut message = Vec::with_capacity(LAN_ACK_LABEL.len() + ID_SIZE);
    message.extend_from_slice(LAN_ACK_LABEL);
    message.extend_from_slice(record_id);
    hmac_sha256(lan_key, &message)
}

/// Compares two secrets without stopping at the first difference.
pub fn constant_time_equals(left: &[u8], right: &[u8]) -> bool {
    left.len() == right.len()
        && left.iter().zip(right).fold(0u8, |difference, (a, b)| difference | (a ^ b)) == 0
}

pub fn padded_length(json_len: usize) -> usize {
    let n = 4 + json_len;
    let step = if n <= PADDING_LINEAR_MAX {
        PADDING_STEP
    } else {
        let mut k = 0u32;
        while (1usize << (k + 1)) <= n {
            k += 1;
        }
        1usize << (k - 3)
    };
    n.div_ceil(step) * step
}

fn pad_json(json: &[u8]) -> Vec<u8> {
    let target = padded_length(json.len());
    let mut out = vec![0u8; target];
    out[..4].copy_from_slice(&(json.len() as u32).to_be_bytes());
    out[4..4 + json.len()].copy_from_slice(json);
    out
}

fn unpad_json(padded: &[u8]) -> Result<Vec<u8>, CryptoError> {
    if padded.len() < 4 {
        return Err(CryptoError::InvalidPadding);
    }
    let len = u32::from_be_bytes([padded[0], padded[1], padded[2], padded[3]]) as usize;
    if len > padded.len() - 4 || padded_length(len) != padded.len() {
        return Err(CryptoError::InvalidPadding);
    }
    if padded[4 + len..].iter().any(|&b| b != 0) {
        return Err(CryptoError::InvalidPadding);
    }
    Ok(padded[4..4 + len].to_vec())
}

pub fn seal_record(
    json: &[u8],
    account_id: &[u8; ID_SIZE],
    data_key: &[u8; KEY_SIZE],
    collection: &str,
    record_id: &[u8; ID_SIZE],
) -> Result<SealedRecord, CryptoError> {
    let write_salt = random_bytes::<KEY_SIZE>();
    let info = frame(&[b"yank-sync/1/record", collection.as_bytes(), record_id]);
    let okm = hkdf_derive(&write_salt, data_key, &info, RECORD_OKM_LEN)?;
    let key: [u8; KEY_SIZE] = slice_to_array(&okm[..KEY_SIZE])?;
    let nonce: [u8; NONCE_SIZE] = slice_to_array(&okm[KEY_SIZE..RECORD_OKM_LEN])?;
    let version_bytes = u64::from(PROTOCOL_VERSION).to_be_bytes();
    let aad = frame(&[
        b"yank-sync/1/record-aad",
        &version_bytes,
        account_id,
        collection.as_bytes(),
        record_id,
        &write_salt,
    ]);
    let padded = pad_json(json);
    let sealed = aes_gcm_seal(&key, &nonce, &padded, &aad)?;
    let mut ciphertext = Vec::with_capacity(1 + sealed.len());
    ciphertext.push(PROTOCOL_VERSION);
    ciphertext.extend_from_slice(&sealed);
    Ok(SealedRecord {
        write_salt,
        ciphertext,
    })
}

/// The most a sealed push payload may hold, before it is written as base64url.
const PUSH_PAYLOAD_LIMIT: usize = 2048;
const PUSH_VERSION: u8 = 1;
const PUSH_NOTICE_KIND: &str = "notice";
pub const PUSH_TITLE_CHARS: usize = 64;
pub const PUSH_BODY_CHARS: usize = 240;

/// An alert for a phone, before it is sealed.
pub struct PushNotice<'a> {
    /// `keep-awake` or `meeting`.
    pub type_name: &'a str,
    pub title: &'a str,
    pub body: &'a str,
    /// The record of the same alert in the `notices` collection.
    pub notice: Option<[u8; ID_SIZE]>,
    /// In seconds since 1970, at most a day ahead.
    pub expires: u64,
}

/// Seals an alert for one phone (docs/SYNC-PROTOCOL.md, "A notice sent to a phone"). The title and body are
/// cut to their limits and the body is cut further, between characters, until the payload fits.
pub fn seal_push_notice(
    notice: &PushNotice<'_>,
    account_id: &[u8; ID_SIZE],
    device_id: &[u8; ID_SIZE],
    push_key: &[u8; KEY_SIZE],
) -> Result<Vec<u8>, CryptoError> {
    let message_id = random_bytes::<ID_SIZE>();
    let salt = random_bytes::<KEY_SIZE>();
    let title: String = notice.title.chars().take(PUSH_TITLE_CHARS).collect();
    let mut body: String = notice.body.chars().take(PUSH_BODY_CHARS).collect();
    let budget = PUSH_PAYLOAD_LIMIT - (1 + KEY_SIZE + TAG_SIZE);
    let encoded = loop {
        let mut fields = serde_json::Map::new();
        fields.insert("id".to_string(), URL_SAFE_NO_PAD.encode(message_id).into());
        fields.insert("kind".to_string(), PUSH_NOTICE_KIND.into());
        fields.insert("type".to_string(), notice.type_name.into());
        fields.insert("title".to_string(), title.clone().into());
        fields.insert("body".to_string(), body.clone().into());
        if let Some(record) = notice.notice {
            fields.insert("notice".to_string(), URL_SAFE_NO_PAD.encode(record).into());
        }
        fields.insert("expires".to_string(), notice.expires.into());
        let json = serde_json::to_vec(&serde_json::Value::Object(fields)).map_err(|_| CryptoError::InvalidLength)?;
        if json.len() <= budget {
            break json;
        }
        if body.pop().is_none() {
            return Err(CryptoError::InvalidLength);
        }
    };
    let info = frame(&[b"yank-sync/1/push", device_id]);
    let okm = hkdf_derive(&salt, push_key, &info, RECORD_OKM_LEN)?;
    let key: [u8; KEY_SIZE] = slice_to_array(&okm[..KEY_SIZE])?;
    let nonce: [u8; NONCE_SIZE] = slice_to_array(&okm[KEY_SIZE..RECORD_OKM_LEN])?;
    let aad = frame(&[b"yank-sync/1/push-aad", account_id, device_id, &salt]);
    let sealed = aes_gcm_seal(&key, &nonce, &encoded, &aad)?;
    let mut payload = Vec::with_capacity(1 + KEY_SIZE + sealed.len());
    payload.push(PUSH_VERSION);
    payload.extend_from_slice(&salt);
    payload.extend_from_slice(&sealed);
    Ok(payload)
}

/// Opens a record with the newest data key that fits, so records written before a key change still open.
pub fn open_record_for_account(
    write_salt: &[u8; KEY_SIZE],
    ciphertext: &[u8],
    keys: &AccountKeys,
    collection: &str,
    record_id: &[u8; ID_SIZE],
) -> Result<Vec<u8>, CryptoError> {
    let mut failure = None;
    for data_key in keys.data_keys() {
        match open_record(write_salt, ciphertext, &keys.account_id, data_key, collection, record_id) {
            Ok(plain) => return Ok(plain),
            Err(err) => {
                failure.get_or_insert(err);
            }
        }
    }
    Err(failure.unwrap_or(CryptoError::DecryptionFailed))
}

/// Opens a record with one data key.
pub fn open_record(
    write_salt: &[u8; KEY_SIZE],
    ciphertext: &[u8],
    account_id: &[u8; ID_SIZE],
    data_key: &[u8; KEY_SIZE],
    collection: &str,
    record_id: &[u8; ID_SIZE],
) -> Result<Vec<u8>, CryptoError> {
    if ciphertext.len() < 1 + TAG_SIZE || ciphertext[0] != PROTOCOL_VERSION {
        return Err(CryptoError::InvalidVersion);
    }
    let info = frame(&[b"yank-sync/1/record", collection.as_bytes(), record_id]);
    let okm = hkdf_derive(write_salt, data_key, &info, RECORD_OKM_LEN)?;
    let key: [u8; KEY_SIZE] = slice_to_array(&okm[..KEY_SIZE])?;
    let nonce: [u8; NONCE_SIZE] = slice_to_array(&okm[KEY_SIZE..RECORD_OKM_LEN])?;
    let version_bytes = u64::from(PROTOCOL_VERSION).to_be_bytes();
    let aad = frame(&[
        b"yank-sync/1/record-aad",
        &version_bytes,
        account_id,
        collection.as_bytes(),
        record_id,
        write_salt,
    ]);
    let padded = aes_gcm_open(&key, &nonce, &ciphertext[1..], &aad)?;
    unpad_json(&padded)
}

pub fn file_chunk_count(length: usize) -> usize {
    if length == 0 {
        1
    } else {
        (length - 1) / FILE_CHUNK_SIZE + 1
    }
}

pub fn sealed_file_size(plain_len: u64) -> Option<u64> {
    let chunks = if plain_len == 0 {
        1u64
    } else {
        (plain_len - 1) / (FILE_CHUNK_SIZE as u64) + 1
    };
    let tags = chunks.checked_mul(TAG_SIZE as u64)?;
    plain_len.checked_add(tags)?.checked_add(1)
}

fn file_chunk_nonce(index: u64, is_final: bool) -> [u8; NONCE_SIZE] {
    let mut nonce = [0u8; NONCE_SIZE];
    nonce[3..11].copy_from_slice(&index.to_be_bytes());
    if is_final {
        nonce[11] = 1;
    }
    nonce
}

fn file_chunk_aad(file_id: &[u8; ID_SIZE]) -> Vec<u8> {
    frame(&[b"yank-sync/1/file-chunk", file_id])
}

/// Seals a file piece by piece, so a large file never sits in memory whole. Pieces are a whole number of
/// chunks, except the last, and together they are exactly the length given first.
pub struct FileSealer {
    file_id: [u8; ID_SIZE],
    file_key: [u8; KEY_SIZE],
    aad: Vec<u8>,
    length: usize,
    chunks: usize,
    index: usize,
    started: bool,
    hasher: Sha256,
}

impl FileSealer {
    pub fn new(length: usize) -> Self {
        let file_id = random_bytes::<ID_SIZE>();
        Self {
            file_id,
            file_key: random_bytes::<KEY_SIZE>(),
            aad: file_chunk_aad(&file_id),
            length,
            chunks: file_chunk_count(length),
            index: 0,
            started: false,
            hasher: Sha256::new(),
        }
    }

    /// The sealed bytes of the next piece. The first piece starts with the protocol version byte.
    pub fn seal(&mut self, piece: &[u8]) -> Result<Vec<u8>, CryptoError> {
        let slices: Vec<&[u8]> = if piece.is_empty() {
            if self.length != 0 {
                return Err(CryptoError::InvalidLength);
            }
            vec![piece]
        } else {
            piece.chunks(FILE_CHUNK_SIZE).collect()
        };
        if self.index + slices.len() > self.chunks {
            return Err(CryptoError::InvalidLength);
        }
        let mut sealed = Vec::with_capacity(1 + piece.len() + slices.len() * TAG_SIZE);
        if !self.started {
            sealed.push(PROTOCOL_VERSION);
            self.started = true;
        }
        for slice in slices {
            let is_final = self.index + 1 == self.chunks;
            if !is_final && slice.len() != FILE_CHUNK_SIZE {
                return Err(CryptoError::InvalidLength);
            }
            let nonce = file_chunk_nonce(self.index as u64, is_final);
            sealed.extend_from_slice(&aes_gcm_seal(&self.file_key, &nonce, slice, &self.aad)?);
            self.index += 1;
        }
        self.hasher.update(piece);
        Ok(sealed)
    }

    /// How the sealed file is held, once every piece is sealed.
    pub fn finish(self) -> Result<FileDescriptor, CryptoError> {
        if self.index != self.chunks {
            return Err(CryptoError::InvalidLength);
        }
        Ok(FileDescriptor {
            id: URL_SAFE_NO_PAD.encode(self.file_id),
            key: URL_SAFE_NO_PAD.encode(self.file_key),
            length: self.length,
            chunks: self.chunks,
            sha256: URL_SAFE_NO_PAD.encode(self.hasher.finalize()),
        })
    }
}

/// Opens a sealed file as its bytes arrive, so a large download never sits in memory whole.
pub struct FileOpener {
    file_key: [u8; KEY_SIZE],
    aad: Vec<u8>,
    length: usize,
    chunks: usize,
    index: usize,
    expects_version: bool,
    expected_hash: [u8; KEY_SIZE],
    hasher: Sha256,
    pending: Vec<u8>,
}

impl FileOpener {
    pub fn new(descriptor: &FileDescriptor) -> Result<Self, CryptoError> {
        if descriptor.chunks != file_chunk_count(descriptor.length) {
            return Err(CryptoError::InvalidLength);
        }
        let file_id: [u8; ID_SIZE] = slice_to_array(
            &URL_SAFE_NO_PAD
                .decode(&descriptor.id)
                .map_err(|_| CryptoError::InvalidLength)?,
        )?;
        let file_key: [u8; KEY_SIZE] = slice_to_array(
            &URL_SAFE_NO_PAD
                .decode(&descriptor.key)
                .map_err(|_| CryptoError::InvalidLength)?,
        )?;
        let expected_hash: [u8; KEY_SIZE] = slice_to_array(
            &URL_SAFE_NO_PAD
                .decode(&descriptor.sha256)
                .map_err(|_| CryptoError::InvalidLength)?,
        )?;
        Ok(Self {
            file_key,
            aad: file_chunk_aad(&file_id),
            length: descriptor.length,
            chunks: descriptor.chunks,
            index: 0,
            expects_version: true,
            expected_hash,
            hasher: Sha256::new(),
            pending: Vec::new(),
        })
    }

    /// Carries on after bytes that were opened before: `plain` is whole chunks that follow the ones already
    /// taken, never reaching the last chunk. Call it again for each next piece.
    pub fn resume(&mut self, plain: &[u8]) -> Result<(), CryptoError> {
        let done = plain.len() / FILE_CHUNK_SIZE;
        if plain.len() % FILE_CHUNK_SIZE != 0 || self.index + done + 1 > self.chunks || !self.pending.is_empty() {
            return Err(CryptoError::InvalidLength);
        }
        self.hasher.update(plain);
        self.index += done;
        self.expects_version = self.index == 0;
        Ok(())
    }

    /// Where in the sealed bytes the next chunk begins.
    pub fn sealed_offset(&self) -> u64 {
        if self.index == 0 && self.expects_version {
            0
        } else {
            1 + (self.index * (FILE_CHUNK_SIZE + TAG_SIZE)) as u64
        }
    }

    /// Takes the next sealed bytes and returns the bytes of every chunk that is now complete.
    pub fn push(&mut self, sealed: &[u8]) -> Result<Vec<u8>, CryptoError> {
        self.pending.extend_from_slice(sealed);
        if self.expects_version {
            let Some(version) = self.pending.first().copied() else {
                return Ok(Vec::new());
            };
            if version != PROTOCOL_VERSION {
                return Err(CryptoError::InvalidVersion);
            }
            self.pending.drain(..1);
            self.expects_version = false;
        }
        let mut opened = Vec::new();
        while self.index < self.chunks {
            let is_final = self.index + 1 == self.chunks;
            let plain_len = if is_final {
                self.length - self.index * FILE_CHUNK_SIZE
            } else {
                FILE_CHUNK_SIZE
            };
            let sealed_len = plain_len + TAG_SIZE;
            if self.pending.len() < sealed_len {
                break;
            }
            let nonce = file_chunk_nonce(self.index as u64, is_final);
            let plain = aes_gcm_open(&self.file_key, &nonce, &self.pending[..sealed_len], &self.aad)?;
            if plain.len() != plain_len {
                return Err(CryptoError::InvalidLength);
            }
            self.hasher.update(&plain);
            opened.extend_from_slice(&plain);
            self.pending.drain(..sealed_len);
            self.index += 1;
        }
        if self.index == self.chunks && !self.pending.is_empty() {
            return Err(CryptoError::InvalidLength);
        }
        Ok(opened)
    }

    /// Checks that every chunk came and that the file has the hash its record names.
    pub fn finish(self) -> Result<(), CryptoError> {
        if self.index != self.chunks || !self.pending.is_empty() {
            return Err(CryptoError::InvalidLength);
        }
        if self.hasher.finalize().as_slice() != &self.expected_hash[..] {
            return Err(CryptoError::HashMismatch);
        }
        Ok(())
    }
}

/// A new id and key for a file of `length` bytes that hash to `sha256`. Its chunks are sealed later, a few at a time,
/// with `seal_chunks_from`.
pub fn describe_file(length: usize, sha256: &[u8; KEY_SIZE]) -> FileDescriptor {
    FileDescriptor {
        id: URL_SAFE_NO_PAD.encode(random_bytes::<ID_SIZE>()),
        key: URL_SAFE_NO_PAD.encode(random_bytes::<KEY_SIZE>()),
        length,
        chunks: file_chunk_count(length),
        sha256: URL_SAFE_NO_PAD.encode(sha256),
    }
}

/// The sealed bytes of the chunks that start at chunk `first_chunk` of the file `descriptor` describes. `plain` is
/// the file's own bytes from that chunk's position, whole chunks except at the end of the file. The sealed chunk
/// zero starts with the version byte.
pub fn seal_chunks_from(descriptor: &FileDescriptor, first_chunk: usize, plain: &[u8]) -> Result<Vec<u8>, CryptoError> {
    if descriptor.chunks != file_chunk_count(descriptor.length) {
        return Err(CryptoError::InvalidLength);
    }
    let file_id: [u8; ID_SIZE] = slice_to_array(
        &URL_SAFE_NO_PAD
            .decode(&descriptor.id)
            .map_err(|_| CryptoError::InvalidLength)?,
    )?;
    let file_key: [u8; KEY_SIZE] = slice_to_array(
        &URL_SAFE_NO_PAD
            .decode(&descriptor.key)
            .map_err(|_| CryptoError::InvalidLength)?,
    )?;
    let aad = file_chunk_aad(&file_id);
    let slices: Vec<&[u8]> = if plain.is_empty() { vec![plain] } else { plain.chunks(FILE_CHUNK_SIZE).collect() };
    if first_chunk + slices.len() > descriptor.chunks {
        return Err(CryptoError::InvalidLength);
    }
    let mut sealed = Vec::with_capacity(1 + plain.len() + slices.len() * TAG_SIZE);
    if first_chunk == 0 {
        sealed.push(PROTOCOL_VERSION);
    }
    for (position, slice) in slices.into_iter().enumerate() {
        let index = first_chunk + position;
        let is_final = index + 1 == descriptor.chunks;
        if !is_final && slice.len() != FILE_CHUNK_SIZE {
            return Err(CryptoError::InvalidLength);
        }
        let nonce = file_chunk_nonce(index as u64, is_final);
        sealed.extend_from_slice(&aes_gcm_seal(&file_key, &nonce, slice, &aad)?);
    }
    Ok(sealed)
}

pub fn seal_file(plain: &[u8]) -> Result<(Vec<u8>, FileDescriptor), CryptoError> {
    let mut sealer = FileSealer::new(plain.len());
    let stored = sealer.seal(plain)?;
    Ok((stored, sealer.finish()?))
}

pub fn open_file(stored: &[u8], descriptor: &FileDescriptor) -> Result<Vec<u8>, CryptoError> {
    let mut opener = FileOpener::new(descriptor)?;
    let plain = opener.push(stored)?;
    opener.finish()?;
    Ok(plain)
}

fn hpke_labeled_extract(suite_id: &[u8], salt: &[u8], label: &[u8], ikm: &[u8]) -> [u8; KEY_SIZE] {
    let mut labeled_ikm =
        Vec::with_capacity(HPKE_PREFIX.len() + suite_id.len() + label.len() + ikm.len());
    labeled_ikm.extend_from_slice(HPKE_PREFIX);
    labeled_ikm.extend_from_slice(suite_id);
    labeled_ikm.extend_from_slice(label);
    labeled_ikm.extend_from_slice(ikm);

    let effective_salt = if salt.is_empty() {
        &[0u8; KEY_SIZE][..]
    } else {
        salt
    };
    let mut mac = <HmacSha256 as Mac>::new_from_slice(effective_salt)
        .unwrap_or_else(|_| unreachable!("HMAC-SHA256 accepts any key size"));
    mac.update(&labeled_ikm);
    let mut result = mac.finalize().into_bytes();
    let mut out = [0u8; KEY_SIZE];
    out.copy_from_slice(&result);
    wipe(&mut result[..]);
    wipe(&mut labeled_ikm);
    out
}

fn hpke_labeled_expand(
    suite_id: &[u8],
    prk: &[u8; KEY_SIZE],
    label: &[u8],
    info: &[u8],
    len: usize,
) -> Result<Vec<u8>, CryptoError> {
    let mut labeled_info =
        Vec::with_capacity(2 + HPKE_PREFIX.len() + suite_id.len() + label.len() + info.len());
    labeled_info.extend_from_slice(&(len as u16).to_be_bytes());
    labeled_info.extend_from_slice(HPKE_PREFIX);
    labeled_info.extend_from_slice(suite_id);
    labeled_info.extend_from_slice(label);
    labeled_info.extend_from_slice(info);
    hkdf_expand(prk, &labeled_info, len)
}

fn hpke_kem_extract_and_expand(dh: &[u8], kem_context: &[u8]) -> Result<[u8; KEY_SIZE], CryptoError> {
    let eae_prk = Wiped(hpke_labeled_extract(&KEM_SUITE_ID, &[], b"eae_prk", dh));
    let shared = Wiped(hpke_labeled_expand(
        &KEM_SUITE_ID,
        &eae_prk,
        b"shared_secret",
        kem_context,
        KEY_SIZE,
    )?);
    slice_to_array(&shared)
}

struct HpkeSchedule {
    key: [u8; KEY_SIZE],
    base_nonce: [u8; NONCE_SIZE],
    exporter_secret: [u8; KEY_SIZE],
}

impl Drop for HpkeSchedule {
    fn drop(&mut self) {
        wipe(&mut self.key);
        wipe(&mut self.base_nonce);
        wipe(&mut self.exporter_secret);
    }
}

fn hpke_key_schedule(
    suite_id: &[u8],
    mode: u8,
    shared_secret: &[u8; KEY_SIZE],
    info: &[u8],
) -> Result<HpkeSchedule, CryptoError> {
    let psk_id_hash = hpke_labeled_extract(suite_id, &[], b"psk_id_hash", &[]);
    let info_hash = hpke_labeled_extract(suite_id, &[], b"info_hash", info);
    let mut context = Vec::with_capacity(1 + KEY_SIZE * 2);
    context.push(mode);
    context.extend_from_slice(&psk_id_hash);
    context.extend_from_slice(&info_hash);

    let secret = Wiped(hpke_labeled_extract(suite_id, shared_secret, b"secret", &[]));
    let key_vec = Wiped(hpke_labeled_expand(suite_id, &secret, b"key", &context, KEY_SIZE)?);
    let nonce_vec = Wiped(hpke_labeled_expand(
        suite_id,
        &secret,
        b"base_nonce",
        &context,
        NONCE_SIZE,
    )?);
    let exporter_vec = Wiped(hpke_labeled_expand(suite_id, &secret, b"exp", &context, KEY_SIZE)?);
    Ok(HpkeSchedule {
        key: slice_to_array(&key_vec)?,
        base_nonce: slice_to_array(&nonce_vec)?,
        exporter_secret: slice_to_array(&exporter_vec)?,
    })
}

fn hpke_export(
    suite_id: &[u8],
    exporter_secret: &[u8; KEY_SIZE],
    context: &[u8],
) -> Result<[u8; KEY_SIZE], CryptoError> {
    let out = Wiped(hpke_labeled_expand(suite_id, exporter_secret, b"sec", context, KEY_SIZE)?);
    slice_to_array(&out)
}

fn hpke_auth_sender(
    recipient_public: &[u8; KEY_SIZE],
    sender_private: &[u8; KEY_SIZE],
    ephemeral_private: &[u8; KEY_SIZE],
) -> Result<([u8; KEY_SIZE], [u8; KEY_SIZE]), CryptoError> {
    let sender_public = x25519_public_from_private(sender_private);
    let enc = x25519_public_from_private(ephemeral_private);
    let dh_e = Wiped(x25519_shared_secret(ephemeral_private, recipient_public)?);
    let dh_s = Wiped(x25519_shared_secret(sender_private, recipient_public)?);
    let mut dh = Wiped([0u8; KEY_SIZE * 2]);
    dh[..KEY_SIZE].copy_from_slice(&dh_e[..]);
    dh[KEY_SIZE..].copy_from_slice(&dh_s[..]);
    let mut kem_context = [0u8; KEY_SIZE * 3];
    kem_context[..KEY_SIZE].copy_from_slice(&enc);
    kem_context[KEY_SIZE..KEY_SIZE * 2].copy_from_slice(recipient_public);
    kem_context[KEY_SIZE * 2..].copy_from_slice(&sender_public);
    let shared = hpke_kem_extract_and_expand(&dh[..], &kem_context)?;
    Ok((enc, shared))
}

fn hpke_auth_recipient(
    recipient_private: &[u8; KEY_SIZE],
    sender_public: &[u8; KEY_SIZE],
    enc: &[u8; KEY_SIZE],
) -> Result<[u8; KEY_SIZE], CryptoError> {
    let recipient_public = x25519_public_from_private(recipient_private);
    let dh_e = Wiped(x25519_shared_secret(recipient_private, enc)?);
    let dh_s = Wiped(x25519_shared_secret(recipient_private, sender_public)?);
    let mut dh = Wiped([0u8; KEY_SIZE * 2]);
    dh[..KEY_SIZE].copy_from_slice(&dh_e[..]);
    dh[KEY_SIZE..].copy_from_slice(&dh_s[..]);
    let mut kem_context = [0u8; KEY_SIZE * 3];
    kem_context[..KEY_SIZE].copy_from_slice(enc);
    kem_context[KEY_SIZE..KEY_SIZE * 2].copy_from_slice(&recipient_public);
    kem_context[KEY_SIZE * 2..].copy_from_slice(sender_public);
    hpke_kem_extract_and_expand(&dh[..], &kem_context)
}

fn hpke_auth_seal(
    plaintext: &[u8],
    recipient_public: &[u8; KEY_SIZE],
    sender_private: &[u8; KEY_SIZE],
    info: &[u8],
    aad: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    let ephemeral_private = Wiped(random_bytes::<KEY_SIZE>());
    let (enc, shared_secret) =
        hpke_auth_sender(recipient_public, sender_private, &ephemeral_private)?;
    let shared_secret = Wiped(shared_secret);
    let schedule = hpke_key_schedule(&HPKE_SUITE_ID, HPKE_MODE_AUTH, &shared_secret, info)?;
    let ct = aes_gcm_seal(&schedule.key, &schedule.base_nonce, plaintext, aad)?;
    let mut out = Vec::with_capacity(KEY_SIZE + ct.len());
    out.extend_from_slice(&enc);
    out.extend_from_slice(&ct);
    Ok(out)
}

fn hpke_auth_open(
    sealed: &[u8],
    recipient_private: &[u8; KEY_SIZE],
    sender_public: &[u8; KEY_SIZE],
    info: &[u8],
    aad: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    if sealed.len() < KEY_SIZE + TAG_SIZE {
        return Err(CryptoError::InvalidLength);
    }
    let enc: [u8; KEY_SIZE] = slice_to_array(&sealed[..KEY_SIZE])?;
    let shared_secret = Wiped(hpke_auth_recipient(recipient_private, sender_public, &enc)?);
    let schedule = hpke_key_schedule(&HPKE_SUITE_ID, HPKE_MODE_AUTH, &shared_secret, info)?;
    aes_gcm_open(&schedule.key, &schedule.base_nonce, &sealed[KEY_SIZE..], aad)
}

fn hpke_base_open(
    enc: &[u8; KEY_SIZE],
    ciphertext: &[u8],
    recipient_private: &[u8; KEY_SIZE],
    info: &[u8],
    aad: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    let recipient_public = x25519_public_from_private(recipient_private);
    let dh = Wiped(x25519_shared_secret(recipient_private, enc)?);
    let mut kem_context = [0u8; KEY_SIZE * 2];
    kem_context[..KEY_SIZE].copy_from_slice(enc);
    kem_context[KEY_SIZE..].copy_from_slice(&recipient_public);
    let shared_secret = Wiped(hpke_kem_extract_and_expand(&dh[..], &kem_context)?);
    let schedule = hpke_key_schedule(&HPKE_SUITE_ID, HPKE_MODE_BASE, &shared_secret, info)?;
    aes_gcm_open(&schedule.key, &schedule.base_nonce, ciphertext, aad)
}

pub fn open_inbox_item(
    inbox_private_key: &[u8; KEY_SIZE],
    xwing_seed: &[u8; KEY_SIZE],
    account_id: &[u8; ID_SIZE],
    item_id: &[u8; ID_SIZE],
    enc: &[u8],
    ciphertext: &[u8],
) -> Result<InboxPlaintext, CryptoError> {
    let padded = match enc.len() {
        KEY_SIZE => {
            let enc_key: [u8; KEY_SIZE] = slice_to_array(enc)?;
            let info = frame(&[b"yank-sync/1/inbox", account_id, item_id]);
            hpke_base_open(&enc_key, ciphertext, inbox_private_key, &info, &[])?
        }
        XWING_ENCAP_SIZE => {
            if !xwing_works() {
                return Err(CryptoError::InboxNeedsAnotherDevice);
            }
            let info = frame(&[b"yank-sync/1/inbox-pq", account_id, item_id]);
            xwing_hpke_open(xwing_seed, &info, enc, ciphertext)?
        }
        _ => return Err(CryptoError::InvalidLength),
    };
    let json = unpad_json(&padded)?;
    let body: RawInboxBody = serde_json::from_slice(&json).map_err(|_| CryptoError::InvalidFrame)?;
    if body.v != PROTOCOL_VERSION {
        return Err(CryptoError::InvalidVersion);
    }
    // Sealed source and kind are not authenticated. The caller labels from the
    // server listing, and falls back to these fields only when the listing omits both.
    let title_ok = body.title.as_deref().map(str::len).unwrap_or(0) <= INBOX_TITLE_LIMIT;
    let sender_ok = body.sender.as_deref().map(str::len).unwrap_or(0) <= INBOX_SENDER_LIMIT;
    let time_ok = body.received_at >= 0 && body.received_at <= i64::MAX / 1000;
    if body.text.len() > INBOX_TEXT_LIMIT || !title_ok || !sender_ok || !time_ok {
        return Err(CryptoError::InvalidFrame);
    }

    let mut attachments = Vec::new();
    if let Some(raw_atts) = body.attachments {
        if raw_atts.len() > INBOX_ATTACHMENT_LIMIT {
            return Err(CryptoError::InvalidFrame);
        }
        for att in raw_atts {
            if att.name.is_empty() || att.mime.is_empty() {
                return Err(CryptoError::InvalidFrame);
            }
            let data = URL_SAFE_NO_PAD
                .decode(&att.data)
                .map_err(|_| CryptoError::InvalidFrame)?;
            if data.is_empty() {
                return Err(CryptoError::InvalidFrame);
            }
            attachments.push(InboxAttachment {
                name: att.name,
                mime: att.mime,
                data,
            });
        }
    }

    // Any other `save` value, an attachment on a note and a second one on a page are invalid (docs/SYNC-PROTOCOL.md, section 10).
    let save = match body.save.as_deref() {
        Some("page") if attachments.len() <= INBOX_PAGE_ATTACHMENT_LIMIT => Some(InboxSave::Page),
        Some("note") if attachments.is_empty() => Some(InboxSave::Note),
        Some(_) => return Err(CryptoError::InvalidFrame),
        None => None,
    };

    Ok(InboxPlaintext {
        save,
        text: body.text,
        title: body.title,
        sender: body.sender,
        source: body.source,
        kind: body.kind,
        received_at: body.received_at,
        attachments,
    })
}

pub fn seal_share(payload: &SharePayload) -> Result<SealedShare, CryptoError> {
    let share_id = random_bytes::<ID_SIZE>();
    let key = random_bytes::<KEY_SIZE>();
    let zero_salt = [0u8; KEY_SIZE];
    let info = frame(&[b"yank-sync/1/share", &share_id]);
    let okm = hkdf_derive(&zero_salt, &key, &info, RECORD_OKM_LEN)?;
    let enc_key: [u8; KEY_SIZE] = slice_to_array(&okm[..KEY_SIZE])?;
    let nonce: [u8; NONCE_SIZE] = slice_to_array(&okm[KEY_SIZE..RECORD_OKM_LEN])?;
    let version_bytes = u64::from(PROTOCOL_VERSION).to_be_bytes();
    let aad = frame(&[b"yank-sync/1/share-aad", &version_bytes, &share_id]);
    let json = serde_json::to_vec(payload).map_err(|_| CryptoError::InvalidFrame)?;
    let padded = pad_json(&json);
    let sealed = aes_gcm_seal(&enc_key, &nonce, &padded, &aad)?;
    let mut ciphertext = Vec::with_capacity(1 + sealed.len());
    ciphertext.push(PROTOCOL_VERSION);
    ciphertext.extend_from_slice(&sealed);
    Ok(SealedShare {
        id_hex: hex::encode(share_id),
        key_fragment: URL_SAFE_NO_PAD.encode(key),
        ciphertext,
    })
}

fn bits_to_digits(bytes: &[u8], count: usize) -> Vec<u8> {
    let mut digits = Vec::with_capacity(count);
    let mut buffer: u32 = 0;
    let mut bits: u32 = 0;
    for &b in bytes {
        buffer = (buffer << 8) | u32::from(b);
        bits += 8;
        while bits >= 5 && digits.len() < count {
            bits -= 5;
            digits.push(((buffer >> bits) & 31) as u8);
        }
        if digits.len() == count {
            break;
        }
    }
    digits
}

fn bits_to_chars(bytes: &[u8], count: usize) -> String {
    bits_to_digits(bytes, count)
        .into_iter()
        .map(|d| CROCKFORD_ALPHABET[usize::from(d)] as char)
        .collect()
}

fn pack_digits(digits: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity((digits.len() * 5).div_ceil(8));
    let mut buffer: u32 = 0;
    let mut bits: u32 = 0;
    for &digit in digits {
        buffer = (buffer << 5) | u32::from(digit);
        bits += 5;
        if bits >= 8 {
            bits -= 8;
            out.push(((buffer >> bits) & 0xff) as u8);
        }
    }
    if bits != 0 {
        out.push(((buffer << (8 - bits)) & 0xff) as u8);
    }
    out
}

fn group4(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + text.len() / 4);
    for (idx, ch) in text.chars().enumerate() {
        if idx > 0 && idx % 4 == 0 {
            out.push('-');
        }
        out.push(ch);
    }
    out
}

fn read_digits(text: &str, expected_count: usize) -> Result<Vec<u8>, CryptoError> {
    let mut digits = Vec::with_capacity(expected_count);
    for raw in text.chars() {
        if matches!(raw, ' ' | '-' | '\n' | '\r' | '\t' | '·') {
            continue;
        }
        let ch = match raw.to_ascii_uppercase() {
            'O' => '0',
            'I' | 'L' => '1',
            other => other,
        };
        let pos = CROCKFORD_ALPHABET
            .iter()
            .position(|&c| c as char == ch)
            .ok_or(CryptoError::InvalidCodeCharacter)?;
        digits.push(pos as u8);
        if digits.len() > expected_count {
            return Err(CryptoError::InvalidCodeLength);
        }
    }
    if digits.len() != expected_count {
        return Err(CryptoError::InvalidCodeLength);
    }
    Ok(digits)
}

fn encode_checked_code(
    bytes: &[u8],
    body_chars: usize,
    check_label: &str,
    check_chars: usize,
) -> String {
    let body = bits_to_chars(bytes, body_chars);
    let label = format!("yank-sync/1/{check_label}");
    let check_hash = sha256(&frame(&[label.as_bytes(), bytes]));
    let check = bits_to_chars(&check_hash, check_chars);
    group4(&format!("{body}{check}"))
}

fn decode_checked_code(
    text: &str,
    body_chars: usize,
    check_label: &str,
    check_chars: usize,
) -> Result<Vec<u8>, CryptoError> {
    let digits = read_digits(text, body_chars + check_chars)?;
    let (body_digits, check_digits) = digits.split_at(body_chars);
    let bytes = pack_digits(body_digits);
    let label = format!("yank-sync/1/{check_label}");
    let check_hash = sha256(&frame(&[label.as_bytes(), &bytes]));
    let expected = bits_to_digits(&check_hash, check_chars);
    if check_digits != expected.as_slice() {
        return Err(CryptoError::InvalidCodeCheck);
    }
    Ok(bytes)
}

pub fn encode_recovery_key(seed: &[u8; SEED_SIZE]) -> String {
    encode_checked_code(seed, 32, "recovery-check", 4)
}

pub fn decode_recovery_key(text: &str) -> Result<[u8; SEED_SIZE], CryptoError> {
    let bytes = decode_checked_code(text, 32, "recovery-check", 4)?;
    slice_to_array(&bytes)
}

fn pairing_commitment(
    sender_public: &[u8; KEY_SIZE],
    random: &[u8; ID_SIZE],
    capability: u8,
) -> Result<[u8; COMMITMENT_SIZE], CryptoError> {
    require_pairing_capability(capability)?;
    let hash = sha256(&frame(&[
        b"yank-sync/1/pairing-commit",
        sender_public,
        random,
        &[capability],
    ]));
    let bytes = pack_digits(&bits_to_digits(&hash, 20));
    slice_to_array(&bytes)
}

fn encode_pairing_code(
    commitment: &[u8; COMMITMENT_SIZE],
    capability: u8,
) -> Result<String, CryptoError> {
    require_pairing_capability(capability)?;
    let body = bits_to_chars(commitment, 20);
    let capability_char = CROCKFORD_ALPHABET[usize::from(capability)] as char;
    let check_hash = sha256(&frame(&[
        b"yank-sync/1/pairing-check",
        commitment,
        &[capability],
    ]));
    let check = bits_to_chars(&check_hash, 4);
    Ok(group4(&format!("{body}{capability_char}{check}")))
}

fn decode_pairing_code(text: &str) -> Result<([u8; COMMITMENT_SIZE], u8), CryptoError> {
    let digits = read_digits(text, PAIRING_CODE_CHARS)?;
    let commitment = slice_to_array(&pack_digits(&digits[..20]))?;
    let capability = digits[20];
    require_pairing_capability(capability)?;
    let check_hash = sha256(&frame(&[
        b"yank-sync/1/pairing-check",
        &commitment,
        &[capability],
    ]));
    let expected = bits_to_digits(&check_hash, 4);
    if digits[21..] != expected {
        return Err(CryptoError::InvalidCodeCheck);
    }
    Ok((commitment, capability))
}

fn derive_pairing_keys(commitment: &[u8; COMMITMENT_SIZE]) -> Result<PairingKeys, CryptoError> {
    let prk = hkdf_extract(b"yank-sync/1/pairing", commitment);
    let pairing_id = hkdf_expand(&prk, &frame(&[b"yank-sync/1/pairing-id"]), ID_SIZE)?;
    let request_key = hkdf_expand(&prk, &frame(&[b"yank-sync/1/pairing-request-key"]), KEY_SIZE)?;
    let response_key = hkdf_expand(&prk, &frame(&[b"yank-sync/1/pairing-response-key"]), KEY_SIZE)?;
    let ack_key = hkdf_expand(&prk, &frame(&[b"yank-sync/1/pairing-ack-envelope-key"]), KEY_SIZE)?;
    Ok(PairingKeys {
        pairing_id: slice_to_array(&pairing_id)?,
        request_key: slice_to_array(&request_key)?,
        response_key: slice_to_array(&response_key)?,
        ack_key: slice_to_array(&ack_key)?,
    })
}

fn encode_confirmation(
    pairing_id: &[u8; ID_SIZE],
    server_address: &str,
    recipient_public: &[u8; KEY_SIZE],
    mlkem_public: &[u8],
) -> String {
    let hash = if mlkem_public.is_empty() {
        sha256(&frame(&[
            b"yank-sync/1/pairing-confirm",
            pairing_id,
            server_address.as_bytes(),
            recipient_public,
        ]))
    } else {
        sha256(&frame(&[
            b"yank-sync/1/pairing-confirm-pq",
            pairing_id,
            server_address.as_bytes(),
            recipient_public,
            mlkem_public,
        ]))
    };
    let bits = pack_digits(&bits_to_digits(&hash, 12));
    encode_checked_code(&bits, 12, "confirm-check", 1)
}

/// The capability bits of a pairing code, which decide whether it starts pairing 1 or pairing 2.
pub fn pairing_code_capability(code: &str) -> Result<u8, CryptoError> {
    decode_pairing_code(code).map(|(_, capability)| capability)
}

pub fn create_pairing_offer(
    server_address: &str,
    now_seconds: u64,
    pairing2: bool,
) -> Result<PairingOffer, CryptoError> {
    let normalized = normalize_server_address(server_address)?;
    let sender_private = random_bytes::<KEY_SIZE>();
    let random = random_bytes::<ID_SIZE>();
    let sender_public = x25519_public_from_private(&sender_private);
    let hybrid_bit = if mlkem_works() {
        CAPABILITY_HYBRID
    } else {
        CAPABILITY_CLASSICAL
    };
    let pairing2_bit = if pairing2 { PAIRING_V2_CAPABILITY } else { 0 };
    let capability = hybrid_bit | pairing2_bit;
    let commitment = pairing_commitment(&sender_public, &random, capability)?;
    let pairing_code = encode_pairing_code(&commitment, capability)?;
    let keys = derive_pairing_keys(&commitment)?;
    Ok(PairingOffer {
        sender_private,
        sender_public,
        random,
        capability,
        commitment,
        pairing_code,
        keys,
        server_address: normalized,
        expires: now_seconds + PAIRING_WINDOW_SECONDS,
    })
}

/// The offer of this device for a code that a new device shows (direction 2). The code commits to the new
/// device's key, so this device's key pair and random bytes are fresh and not part of the code.
pub fn create_scanned_offer(
    code: &str,
    server_address: &str,
    now_seconds: u64,
) -> Result<PairingOffer, CryptoError> {
    let normalized = normalize_server_address(server_address)?;
    let (commitment, capability) = decode_pairing_code(code)?;
    if !is_scanned_code(capability) {
        return Err(CryptoError::UnsupportedCapability);
    }
    let sender_private = random_bytes::<KEY_SIZE>();
    Ok(PairingOffer {
        sender_public: x25519_public_from_private(&sender_private),
        sender_private,
        random: random_bytes::<ID_SIZE>(),
        capability,
        commitment,
        pairing_code: encode_pairing_code(&commitment, capability)?,
        keys: derive_pairing_keys(&commitment)?,
        server_address: normalized,
        expires: now_seconds + PAIRING_WINDOW_SECONDS,
    })
}

pub fn create_pairing_request(
    code: &str,
    server_address: &str,
    now_seconds: u64,
) -> Result<PairingRequestState, CryptoError> {
    start_pairing_request(code, server_address, now_seconds, false, |keys, recipient_public, mlkem_public, server| {
        let nonce = random_bytes::<NONCE_SIZE>();
        let (plaintext, aad_label): (Vec<u8>, &[u8]) = if mlkem_public.is_empty() {
            (recipient_public.to_vec(), b"yank-sync/1/pairing-request")
        } else {
            (
                frame(&[recipient_public, mlkem_public]),
                b"yank-sync/1/pairing-request-pq",
            )
        };
        let aad = frame(&[aad_label, &keys.pairing_id, server.as_bytes()]);
        let message = seal_pairing_envelope(&keys.request_key, &nonce, &plaintext, &aad)?;
        let confirmation = encode_confirmation(&keys.pairing_id, server, recipient_public, mlkem_public);
        Ok((message, confirmation))
    })
}

/// The device that joins is who it says it is: the fields of the hello of pairing 2.
pub struct HelloIdentity<'a> {
    pub thumbprint: &'a [u8; KEY_SIZE],
    pub platform: &'a str,
    pub name: &'a str,
    pub wrap_key: &'a [u8; KEY_SIZE],
}

/// The hello of pairing 2: the guest's keys, the thumbprint of its DPoP key, its platform, its name and its wrap key.
pub fn create_pairing_hello(
    code: &str,
    server_address: &str,
    now_seconds: u64,
    identity: &HelloIdentity<'_>,
) -> Result<PairingRequestState, CryptoError> {
    if !(1..=PAIRING_PLATFORM_MAX_BYTES).contains(&identity.platform.len())
        || !(1..=DEVICE_LABEL_MAX_BYTES).contains(&identity.name.len())
    {
        return Err(CryptoError::InvalidHello);
    }
    start_pairing_request(code, server_address, now_seconds, true, |keys, recipient_public, mlkem_public, server| {
        let nonce = random_bytes::<NONCE_SIZE>();
        let plaintext = frame(&[
            recipient_public,
            mlkem_public,
            identity.thumbprint,
            identity.platform.as_bytes(),
            identity.name.as_bytes(),
            identity.wrap_key,
        ]);
        let aad = frame(&[b"yank-sync/1/pairing-hello", &keys.pairing_id, server.as_bytes()]);
        Ok((seal_pairing_envelope(&keys.request_key, &nonce, &plaintext, &aad)?, String::new()))
    })
}

type SealedPairingRequest = (Vec<u8>, String);

/// `seal` returns the message to post and the typed confirmation, which is empty in pairing 2.
fn start_pairing_request(
    code: &str,
    server_address: &str,
    now_seconds: u64,
    pairing2: bool,
    seal: impl FnOnce(&PairingKeys, &[u8; KEY_SIZE], &[u8], &str) -> Result<SealedPairingRequest, CryptoError>,
) -> Result<PairingRequestState, CryptoError> {
    let normalized = normalize_server_address(server_address)?;
    let (commitment, capability) = decode_pairing_code(code)?;
    if is_scanned_code(capability) {
        return Err(CryptoError::ScannedCode);
    }
    if is_pairing2(capability) != pairing2 {
        return Err(CryptoError::UnsupportedCapability);
    }
    let recipient_private = random_bytes::<KEY_SIZE>();
    let keys = derive_pairing_keys(&commitment)?;
    let recipient_public = x25519_public_from_private(&recipient_private);
    let (mlkem_seed, mlkem_public) = if is_hybrid(capability) && mlkem_works() {
        let seed = random_bytes::<MLKEM_SEED_SIZE>();
        let public_key = mlkem_public_key(&seed)?;
        (seed.to_vec(), public_key)
    } else {
        (Vec::new(), Vec::new())
    };
    let (message, confirmation) = seal(&keys, &recipient_public, &mlkem_public, &normalized)?;
    let request_hash = sha256(&message);
    Ok(PairingRequestState {
        recipient_private,
        recipient_public,
        capability,
        mlkem_seed,
        mlkem_public,
        commitment,
        keys,
        message,
        request_hash,
        confirmation,
        server_address: normalized,
        expires: now_seconds + PAIRING_WINDOW_SECONDS,
    })
}

fn seal_pairing_envelope(
    key: &[u8; KEY_SIZE],
    nonce: &[u8; NONCE_SIZE],
    plaintext: &[u8],
    aad: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    let ct = aes_gcm_seal(key, nonce, plaintext, aad)?;
    let mut message = Vec::with_capacity(1 + NONCE_SIZE + ct.len());
    message.push(PROTOCOL_VERSION);
    message.extend_from_slice(nonce);
    message.extend_from_slice(&ct);
    Ok(message)
}

pub fn open_pairing_request_for_offer(
    offer: &PairingOffer,
    request_message: &[u8],
) -> Result<OpenedPairingRequest, CryptoError> {
    if request_message.first() != Some(&PROTOCOL_VERSION) {
        return Err(CryptoError::InvalidVersion);
    }
    let (recipient_public, mlkem_public) = if request_message.len() == CLASSICAL_REQUEST_SIZE {
        let pk = open_pairing_envelope(
            request_message,
            &offer.keys.request_key,
            &frame(&[
                b"yank-sync/1/pairing-request",
                &offer.keys.pairing_id,
                offer.server_address.as_bytes(),
            ]),
        )?;
        let recipient_public: [u8; KEY_SIZE] = slice_to_array(&pk)?;
        (recipient_public, Vec::new())
    } else if request_message.len() == HYBRID_REQUEST_SIZE {
        if !is_hybrid(offer.capability) || !mlkem_works() {
            return Err(CryptoError::InvalidKey);
        }
        let plaintext = open_pairing_envelope(
            request_message,
            &offer.keys.request_key,
            &frame(&[
                b"yank-sync/1/pairing-request-pq",
                &offer.keys.pairing_id,
                offer.server_address.as_bytes(),
            ]),
        )?;
        let fields = unframe(&plaintext, &[KEY_SIZE, MLKEM_PUBLIC_SIZE])?;
        (slice_to_array(&fields[0])?, fields[1].clone())
    } else {
        return Err(CryptoError::InvalidLength);
    };
    let request_hash = sha256(request_message);
    let confirmation = encode_confirmation(
        &offer.keys.pairing_id,
        &offer.server_address,
        &recipient_public,
        &mlkem_public,
    );
    Ok(OpenedPairingRequest {
        recipient_public,
        mlkem_public,
        request_hash,
        confirmation,
    })
}

pub fn create_pairing_response(
    offer: &PairingOffer,
    recipient_public: &[u8; KEY_SIZE],
    mlkem_public: &[u8],
    request_hash: &[u8; KEY_SIZE],
    chain: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    if !is_key_chain_size(chain.len()) {
        return Err(CryptoError::InvalidLength);
    }
    let sealed = if mlkem_public.is_empty() {
        let info = frame(&[
            b"yank-sync/1/pairing-seed",
            &offer.keys.pairing_id,
            offer.server_address.as_bytes(),
            recipient_public,
            &offer.sender_public,
            request_hash,
        ]);
        let expiry_bytes = offer.expires.to_be_bytes();
        hpke_auth_seal(
            &frame(&[chain, &expiry_bytes]),
            recipient_public,
            &offer.sender_private,
            &info,
            &[],
        )?
    } else {
        seal_hybrid_pairing(offer, recipient_public, mlkem_public, request_hash, chain)?
    };
    seal_pairing_outer(offer, recipient_public, request_hash, &sealed)
}

fn seal_pairing_outer(
    offer: &PairingOffer,
    recipient_public: &[u8; KEY_SIZE],
    request_hash: &[u8; KEY_SIZE],
    sealed: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    let response_plaintext = frame(&[&offer.sender_public, &offer.random, sealed]);
    let response_aad = frame(&[
        b"yank-sync/1/pairing-response",
        &offer.keys.pairing_id,
        offer.server_address.as_bytes(),
        recipient_public,
        request_hash,
    ]);
    let nonce = random_bytes::<NONCE_SIZE>();
    let ct = aes_gcm_seal(
        &offer.keys.response_key,
        &nonce,
        &response_plaintext,
        &response_aad,
    )?;
    let mut out = Vec::with_capacity(1 + NONCE_SIZE + ct.len());
    out.push(PROTOCOL_VERSION);
    out.extend_from_slice(&nonce);
    out.extend_from_slice(&ct);
    Ok(out)
}

fn open_pairing_envelope(
    message: &[u8],
    key: &[u8; KEY_SIZE],
    aad: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    if message.first() != Some(&PROTOCOL_VERSION) || message.len() < 1 + NONCE_SIZE + TAG_SIZE {
        return Err(CryptoError::InvalidVersion);
    }
    let nonce: [u8; NONCE_SIZE] = slice_to_array(&message[1..1 + NONCE_SIZE])?;
    aes_gcm_open(key, &nonce, &message[1 + NONCE_SIZE..], aad)
}

pub fn open_pairing_response(
    response_bytes: &[u8],
    request: &PairingRequestState,
    now_seconds: u64,
) -> Result<Vec<u8>, CryptoError> {
    if now_seconds >= request.expires {
        return Err(CryptoError::PairingExpired);
    }
    let payload = open_pairing_envelope(
        response_bytes,
        &request.keys.response_key,
        &frame(&[
            b"yank-sync/1/pairing-response",
            &request.keys.pairing_id,
            request.server_address.as_bytes(),
            &request.recipient_public,
            &request.request_hash,
        ]),
    )?;
    if request.mlkem_public.is_empty() {
        open_classical_pairing_seed(&payload, request, now_seconds)
    } else {
        open_hybrid_pairing_seed(&payload, request, now_seconds)
    }
}

/// Opens a hello posted to this offer's code. Anything else in the mailbox is refused.
pub fn open_pairing_hello(offer: &PairingOffer, message: &[u8]) -> Result<PairingHello, CryptoError> {
    if !offer.is_pairing2() {
        return Err(CryptoError::UnsupportedCapability);
    }
    let scanned = offer.is_scanned();
    let plaintext = open_pairing_envelope(
        message,
        &offer.keys.request_key,
        &frame(&[
            b"yank-sync/1/pairing-hello",
            &offer.keys.pairing_id,
            offer.server_address.as_bytes(),
        ]),
    )?;
    let fields = read_frame(
        &plaintext,
        if scanned {
            PAIRING_SCANNED_HELLO_FIELDS
        } else {
            PAIRING_HELLO_FIELDS
        },
    )?;
    if scanned {
        let sender_public: [u8; KEY_SIZE] = slice_to_array(&fields[0]).map_err(|_| CryptoError::InvalidHello)?;
        let random: [u8; ID_SIZE] = slice_to_array(&fields[6]).map_err(|_| CryptoError::InvalidHello)?;
        let commitment = pairing_commitment(&sender_public, &random, offer.capability)?;
        if !constant_time_equals(&commitment, &offer.commitment) {
            return Err(CryptoError::InvalidHello);
        }
    }
    let mlkem_allowed = fields[1].len() == MLKEM_PUBLIC_SIZE && is_hybrid(offer.capability) && mlkem_works();
    let platform_length = fields[3].len();
    let name_length = fields[4].len();
    if fields[0].len() != KEY_SIZE
        || fields[2].len() != KEY_SIZE
        || fields[5].len() != KEY_SIZE
        || (!fields[1].is_empty() && !mlkem_allowed)
        || !(1..=PAIRING_PLATFORM_MAX_BYTES).contains(&platform_length)
        || !(1..=DEVICE_LABEL_MAX_BYTES).contains(&name_length)
    {
        return Err(CryptoError::InvalidHello);
    }
    let platform = String::from_utf8(fields[3].clone()).map_err(|_| CryptoError::InvalidHello)?;
    let name = String::from_utf8(fields[4].clone()).map_err(|_| CryptoError::InvalidHello)?;
    Ok(PairingHello {
        request_hash: sha256(message),
        public_key: slice_to_array(&fields[0])?,
        mlkem_public: fields[1].clone(),
        thumbprint: slice_to_array(&fields[2])?,
        wrap_key: slice_to_array(&fields[5])?,
        name,
        platform,
    })
}

/// The host answers the hello the person picked. Both devices compute the same six digits from it.
pub fn create_pairing_ack(offer: &PairingOffer, hello: &PairingHello) -> Result<PairingAck, CryptoError> {
    let shared = x25519_shared_secret(&offer.sender_private, &hello.public_key)?;
    let transcript = pairing_transcript(
        &offer.keys.pairing_id,
        &offer.server_address,
        &offer.sender_public,
        &hello.public_key,
        &hello.mlkem_public,
        &hello.request_hash,
        offer.capability,
    );
    let proof = pairing_proof(&shared, &transcript)?;
    let aad = frame(&[
        b"yank-sync/1/pairing-ack",
        &offer.keys.pairing_id,
        offer.server_address.as_bytes(),
        &hello.request_hash,
    ]);
    let nonce = random_bytes::<NONCE_SIZE>();
    let plaintext = frame(&[&offer.sender_public, &offer.random, &proof.mac]);
    let sealed = aes_gcm_seal(&offer.keys.ack_key, &nonce, &plaintext, &aad)?;
    let mut message = Vec::with_capacity(1 + NONCE_SIZE + sealed.len());
    message.push(PROTOCOL_VERSION);
    message.extend_from_slice(&nonce);
    message.extend_from_slice(&sealed);
    Ok(PairingAck {
        message,
        digits: proof.digits,
    })
}

/// The digits for the guest once the mailbox holds the host's answer to its hello, or None while no answer
/// is there. An answer from a key that the code does not name, or with a wrong proof, is an error.
pub fn open_pairing_ack(
    request: &PairingRequestState,
    responses: &[Vec<u8>],
) -> Result<Option<String>, CryptoError> {
    let aad = frame(&[
        b"yank-sync/1/pairing-ack",
        &request.keys.pairing_id,
        request.server_address.as_bytes(),
        &request.request_hash,
    ]);
    for message in responses {
        let Ok(payload) = open_pairing_envelope(message, &request.keys.ack_key, &aad) else {
            continue;
        };
        let fields = unframe(&payload, &[KEY_SIZE, ID_SIZE, KEY_SIZE])?;
        let host_public: [u8; KEY_SIZE] = slice_to_array(&fields[0])?;
        let random: [u8; ID_SIZE] = slice_to_array(&fields[1])?;
        if pairing_commitment(&host_public, &random, request.capability)? != request.commitment {
            return Err(CryptoError::CommitmentMismatch);
        }
        let transcript = pairing_transcript(
            &request.keys.pairing_id,
            &request.server_address,
            &host_public,
            &request.recipient_public,
            &request.mlkem_public,
            &request.request_hash,
            request.capability,
        );
        let shared = x25519_shared_secret(&request.recipient_private, &host_public)?;
        let proof = pairing_proof(&shared, &transcript)?;
        if !constant_time_equals(&proof.mac, &fields[2]) {
            return Err(CryptoError::InvalidAck);
        }
        return Ok(Some(proof.digits));
    }
    Ok(None)
}

fn pairing_transcript(
    pairing_id: &[u8; ID_SIZE],
    server_address: &str,
    host_public: &[u8; KEY_SIZE],
    guest_public: &[u8; KEY_SIZE],
    mlkem_public: &[u8],
    request_hash: &[u8; KEY_SIZE],
    capability: u8,
) -> Vec<u8> {
    frame(&[
        b"yank-sync/1/pairing-transcript",
        pairing_id,
        server_address.as_bytes(),
        host_public,
        guest_public,
        mlkem_public,
        request_hash,
        &[capability],
    ])
}

fn pairing_proof(shared: &[u8; KEY_SIZE], transcript: &[u8]) -> Result<PairingProof, CryptoError> {
    let prk = hkdf_extract(b"yank-sync/1/pairing-ack", shared);
    let mac_key_bytes = hkdf_expand(&prk, &frame(&[b"yank-sync/1/pairing-ack-key", transcript]), KEY_SIZE)?;
    let mac = hkdf_extract(&mac_key_bytes, &frame(&[b"yank-sync/1/pairing-ack-mac", transcript]));
    let check = hkdf_expand(
        &prk,
        &frame(&[b"yank-sync/1/pairing-check-digits", transcript]),
        PAIRING_CHECK_BYTES,
    )?;
    let check_bytes: [u8; PAIRING_CHECK_BYTES] = slice_to_array(&check)?;
    let number = u32::from_be_bytes(check_bytes) % PAIRING_CHECK_MODULUS;
    Ok(PairingProof {
        mac,
        digits: format!("{number:0width$}", width = PAIRING_CHECK_DIGITS),
    })
}

/// The wrap key pair of a device: X25519 from its 20-byte secret, which never leaves the device.
pub fn device_wrap_keys(secret: &[u8; SEED_SIZE]) -> Result<DeviceWrapKeys, CryptoError> {
    let prk = hkdf_extract(b"yank-sync/1/device-wrap", secret);
    let private = hkdf_expand(&prk, &frame(&[b"yank-sync/1/device-wrap-key"]), KEY_SIZE)?;
    let private_key: [u8; KEY_SIZE] = slice_to_array(&private)?;
    Ok(DeviceWrapKeys {
        public_key: x25519_public_from_private(&private_key),
        private_key,
    })
}

/// The proof, under the account's data key, that a device with this wrap key belongs to the account.
pub fn device_mac(
    data_key: &[u8; KEY_SIZE],
    account_id: &[u8; ID_SIZE],
    thumbprint: &[u8; KEY_SIZE],
    wrap_key: &[u8; KEY_SIZE],
    name: &str,
    kind: &str,
) -> Result<[u8; KEY_SIZE], CryptoError> {
    hmac_sha256(
        data_key,
        &frame(&[
            b"yank-sync/1/device-mac",
            account_id,
            thumbprint,
            wrap_key,
            name.as_bytes(),
            kind.as_bytes(),
        ]),
    )
}

/// The id the server keeps for a device in place of its name: it joins the encrypted device list to the server's.
pub fn device_ref(device_id: &[u8; ID_SIZE]) -> [u8; KEY_SIZE] {
    sha256(&frame(&[b"yank-sync/1/device-ref", device_id]))
}

fn key_wrap_info(
    account_id: &[u8; ID_SIZE],
    epoch: u32,
    recipient_public: &[u8; KEY_SIZE],
    sender_public: &[u8; KEY_SIZE],
) -> Vec<u8> {
    frame(&[
        b"yank-sync/1/key-wrap",
        account_id,
        &epoch.to_be_bytes(),
        recipient_public,
        sender_public,
    ])
}

/// Opens the key chain another device sealed to this device's wrap key for `epoch`. The sealed text holds the
/// epoch and the whole chain, which has `min(epoch + 1, 16)` keys.
pub fn open_key_wrap(
    wrapped: &[u8],
    epoch: u32,
    account_id: &[u8; ID_SIZE],
    recipient: &DeviceWrapKeys,
    sender_public: &[u8; KEY_SIZE],
) -> Result<Vec<u8>, CryptoError> {
    if wrapped.len() > MAX_KEY_WRAP_BYTES {
        return Err(CryptoError::InvalidKeyWrap);
    }
    let info = key_wrap_info(account_id, epoch, &recipient.public_key, sender_public);
    let plaintext = hpke_auth_open(wrapped, &recipient.private_key, sender_public, &info, &info)?;
    let mut fields = read_frame(&plaintext, 2)?;
    let epoch_bytes: [u8; EPOCH_SIZE] = slice_to_array(&fields[0])?;
    let chain = fields.swap_remove(1);
    let key_count = usize::try_from(epoch)
        .unwrap_or(usize::MAX)
        .saturating_add(1)
        .min(KEY_CHAIN_MAX_KEYS);
    if u32::from_be_bytes(epoch_bytes) != epoch || chain.len() != key_count * SEED_SIZE {
        return Err(CryptoError::InvalidKeyWrap);
    }
    Ok(chain)
}

/// Where this device's own newest key sits in a chain it was sent: the position of the key whose data key vouches
/// for the sender. The chain must start with the same first key, hold that key before its last place, and only
/// keys this device holds before it, in the same order.
pub fn key_wrap_anchor(held_chain: &[u8], chain: &[u8]) -> Result<usize, CryptoError> {
    let held: Vec<&[u8]> = held_chain.chunks_exact(SEED_SIZE).collect();
    let sent: Vec<&[u8]> = chain.chunks_exact(SEED_SIZE).collect();
    let (newest, earlier) = held.split_last().ok_or(CryptoError::InvalidKeyWrap)?;
    let position = sent
        .iter()
        .position(|key| constant_time_equals(key, newest))
        .ok_or(CryptoError::InvalidKeyWrap)?;
    let mut remaining = earlier.iter();
    let order_kept = sent[..position]
        .iter()
        .all(|key| remaining.any(|known| constant_time_equals(known, key)));
    if position + 1 >= sent.len() || !constant_time_equals(sent[0], held[0]) || !order_kept {
        return Err(CryptoError::InvalidKeyWrap);
    }
    Ok(position)
}

/// The data key of each key of a chain, oldest first. Each comes from its own key alone.
pub fn chain_data_keys(chain: &[u8]) -> Result<Vec<[u8; KEY_SIZE]>, CryptoError> {
    if !is_key_chain_size(chain.len()) {
        return Err(CryptoError::InvalidLength);
    }
    chain
        .chunks_exact(SEED_SIZE)
        .map(|link| derive_seed_keys(link).map(|keys| keys.data_key))
        .collect()
}

/// Seals the new key chain to one device's wrap key, from the wrap key pair of the device that rotates the key.
pub fn seal_key_wrap(
    chain: &[u8],
    epoch: u32,
    account_id: &[u8; ID_SIZE],
    recipient_public: &[u8; KEY_SIZE],
    sender: &DeviceWrapKeys,
) -> Result<Vec<u8>, CryptoError> {
    if !is_key_chain_size(chain.len()) {
        return Err(CryptoError::InvalidLength);
    }
    let info = key_wrap_info(account_id, epoch, recipient_public, &sender.public_key);
    let plaintext = frame(&[&epoch.to_be_bytes(), chain]);
    hpke_auth_seal(&plaintext, recipient_public, &sender.private_key, &info, &info)
}

/// What the recovery key stands for: the handle that names the recovery data on the server, the key pair that
/// the key chain is sealed to, and the key pair that proves the person holds the recovery key.
pub struct RecoveryKeys {
    pub handle: [u8; ID_SIZE],
    pub seal_private: [u8; KEY_SIZE],
    pub seal_public: [u8; KEY_SIZE],
    pub authority_private: [u8; KEY_SIZE],
    pub authority_public: [u8; KEY_SIZE],
}

/// True when the recovery data that a server lists, named by its handle, belongs to the recovery key in this text.
pub fn recovery_handle_matches(recovery_text: &str, listed_handle: &str) -> Result<bool, CryptoError> {
    let keys = recovery_keys(&decode_recovery_key(recovery_text)?)?;
    Ok(URL_SAFE_NO_PAD.encode(keys.handle) == listed_handle)
}

pub fn recovery_keys(recovery: &[u8; SEED_SIZE]) -> Result<RecoveryKeys, CryptoError> {
    let prk = hkdf_extract(b"yank-sync/1/recovery", recovery);
    let handle = hkdf_expand(&prk, &frame(&[b"yank-sync/1/recovery-handle"]), ID_SIZE)?;
    let seal = hkdf_expand(&prk, &frame(&[b"yank-sync/1/recovery-seal-key"]), KEY_SIZE)?;
    let authority = hkdf_expand(&prk, &frame(&[b"yank-sync/1/recovery-authority-key"]), KEY_SIZE)?;
    let seal_private: [u8; KEY_SIZE] = slice_to_array(&seal)?;
    let authority_private: [u8; KEY_SIZE] = slice_to_array(&authority)?;
    Ok(RecoveryKeys {
        handle: slice_to_array(&handle)?,
        seal_public: x25519_public_from_private(&seal_private),
        seal_private,
        authority_public: x25519_public_from_private(&authority_private),
        authority_private,
    })
}

/// The proof, under the account's newest data key, that the recovery data on the server is the account's own.
pub fn recovery_mac(
    data_key: &[u8; KEY_SIZE],
    account_id: &[u8; ID_SIZE],
    handle: &[u8; ID_SIZE],
    authority_public: &[u8; KEY_SIZE],
    seal_public: &[u8; KEY_SIZE],
) -> Result<[u8; KEY_SIZE], CryptoError> {
    hmac_sha256(
        data_key,
        &frame(&[
            b"yank-sync/1/recovery-mac",
            account_id,
            handle,
            authority_public,
            seal_public,
        ]),
    )
}

fn recovery_blob_info(handle: &[u8; ID_SIZE]) -> Vec<u8> {
    frame(&[b"yank-sync/1/recovery-blob", handle])
}

/// The whole key chain sealed to the recovery seal key: the public key of a fresh sender pair, then the seal.
pub fn seal_recovery_blob(
    chain: &[u8],
    seal_public: &[u8; KEY_SIZE],
    handle: &[u8; ID_SIZE],
) -> Result<Vec<u8>, CryptoError> {
    if !is_key_chain_size(chain.len()) {
        return Err(CryptoError::InvalidLength);
    }
    let sender_private = Wiped(random_bytes::<KEY_SIZE>());
    let sender_public = x25519_public_from_private(&sender_private);
    let info = recovery_blob_info(handle);
    let sealed = hpke_auth_seal(chain, seal_public, &sender_private, &info, &info)?;
    let mut blob = Vec::with_capacity(KEY_SIZE + sealed.len());
    blob.extend_from_slice(&sender_public);
    blob.extend_from_slice(&sealed);
    Ok(blob)
}

/// Opens the key chain from a recovery blob with the recovery seal key.
pub fn open_recovery_blob(blob: &[u8], keys: &RecoveryKeys) -> Result<Vec<u8>, CryptoError> {
    if blob.len() < KEY_SIZE {
        return Err(CryptoError::InvalidLength);
    }
    let (sender, sealed) = blob.split_at(KEY_SIZE);
    let sender_public: [u8; KEY_SIZE] = slice_to_array(sender)?;
    let info = recovery_blob_info(&keys.handle);
    let chain = hpke_auth_open(sealed, &keys.seal_private, &sender_public, &info, &info)?;
    if !is_key_chain_size(chain.len()) {
        return Err(CryptoError::InvalidLength);
    }
    Ok(chain)
}

fn open_classical_pairing_seed(
    payload: &[u8],
    request: &PairingRequestState,
    now_seconds: u64,
) -> Result<Vec<u8>, CryptoError> {
    let parts = read_frame(payload, 3)?;
    if parts[0].len() != KEY_SIZE
        || parts[1].len() != ID_SIZE
        || !parts[2]
            .len()
            .checked_sub(CLASSICAL_SEALED_OVERHEAD)
            .is_some_and(is_key_chain_size)
    {
        return Err(CryptoError::InvalidLength);
    }
    let sender_public: [u8; KEY_SIZE] = slice_to_array(&parts[0])?;
    let random: [u8; ID_SIZE] = slice_to_array(&parts[1])?;
    let computed = pairing_commitment(&sender_public, &random, request.capability)?;
    if computed != request.commitment {
        return Err(CryptoError::CommitmentMismatch);
    }
    let info = frame(&[
        b"yank-sync/1/pairing-seed",
        &request.keys.pairing_id,
        request.server_address.as_bytes(),
        &request.recipient_public,
        &sender_public,
        &request.request_hash,
    ]);
    let hpke_plain = hpke_auth_open(
        &parts[2],
        &request.recipient_private,
        &sender_public,
        &info,
        &[],
    )?;
    seed_from_plaintext(&hpke_plain, now_seconds)
}

fn open_hybrid_pairing_seed(
    payload: &[u8],
    request: &PairingRequestState,
    now_seconds: u64,
) -> Result<Vec<u8>, CryptoError> {
    let parts = read_frame(payload, 3).map_err(|_| CryptoError::CommitmentMismatch)?;
    if parts[0].len() != KEY_SIZE
        || parts[1].len() != ID_SIZE
        || !parts[2]
            .len()
            .checked_sub(KEY_SIZE + MLKEM_CIPHERTEXT_SIZE + HYBRID_SEED_OVERHEAD)
            .is_some_and(is_key_chain_size)
    {
        return Err(CryptoError::CommitmentMismatch);
    }
    let sender_public: [u8; KEY_SIZE] =
        slice_to_array(&parts[0]).map_err(|_| CryptoError::CommitmentMismatch)?;
    let random: [u8; ID_SIZE] =
        slice_to_array(&parts[1]).map_err(|_| CryptoError::CommitmentMismatch)?;
    let computed = pairing_commitment(&sender_public, &random, request.capability)?;
    if computed != request.commitment {
        return Err(CryptoError::CommitmentMismatch);
    }
    let sealed = &parts[2];
    let enc: [u8; KEY_SIZE] =
        slice_to_array(&sealed[..KEY_SIZE]).map_err(|_| CryptoError::CommitmentMismatch)?;
    let mlkem_ct = &sealed[KEY_SIZE..KEY_SIZE + MLKEM_CIPHERTEXT_SIZE];
    let seed_ct = &sealed[KEY_SIZE + MLKEM_CIPHERTEXT_SIZE..];
    let info = frame(&[
        b"yank-sync/1/pairing-pq",
        &request.keys.pairing_id,
        request.server_address.as_bytes(),
        &request.recipient_public,
        &sender_public,
        &request.mlkem_public,
        &request.request_hash,
    ]);
    let exporter = Wiped(
        hpke_auth_export(&request.recipient_private, &sender_public, &enc, &info)
            .map_err(|_| CryptoError::CommitmentMismatch)?,
    );
    let mlkem_seed = Wiped(
        slice_to_array::<MLKEM_SEED_SIZE>(&request.mlkem_seed)
            .map_err(|_| CryptoError::CommitmentMismatch)?,
    );
    let shared = Wiped(
        mlkem_decapsulate(&mlkem_seed, mlkem_ct).map_err(|_| CryptoError::CommitmentMismatch)?,
    );
    let aad = frame(&[
        b"yank-sync/1/pairing-hybrid-aad",
        &request.keys.pairing_id,
        request.server_address.as_bytes(),
        &request.recipient_public,
        &sender_public,
        &request.mlkem_public,
        mlkem_ct,
        &enc,
        &request.request_hash,
        &[request.capability],
    ]);
    let (key, nonce) = hybrid_seed_material(&exporter, &shared)?;
    let key = Wiped(key);
    let nonce = Wiped(nonce);
    let mut plaintext =
        aes_gcm_open(&key, &nonce, seed_ct, &aad).map_err(|_| CryptoError::CommitmentMismatch)?;
    let seed = seed_from_plaintext(&plaintext, now_seconds);
    wipe(&mut plaintext);
    seed
}

fn seal_hybrid_pairing(
    offer: &PairingOffer,
    recipient_public: &[u8; KEY_SIZE],
    mlkem_public: &[u8],
    request_hash: &[u8; KEY_SIZE],
    chain: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    if !is_hybrid(offer.capability) || !mlkem_works() || mlkem_public.len() != MLKEM_PUBLIC_SIZE {
        return Err(CryptoError::InvalidKey);
    }
    let info = frame(&[
        b"yank-sync/1/pairing-pq",
        &offer.keys.pairing_id,
        offer.server_address.as_bytes(),
        recipient_public,
        &offer.sender_public,
        mlkem_public,
        request_hash,
    ]);
    let (enc, exporter) = hpke_auth_export_enc(recipient_public, &offer.sender_private, &info)?;
    let exporter = Wiped(exporter);
    let (shared, mlkem_ct) = mlkem_encapsulate(mlkem_public)?;
    let shared = Wiped(shared);
    let aad = frame(&[
        b"yank-sync/1/pairing-hybrid-aad",
        &offer.keys.pairing_id,
        offer.server_address.as_bytes(),
        recipient_public,
        &offer.sender_public,
        mlkem_public,
        &mlkem_ct,
        &enc,
        request_hash,
        &[offer.capability],
    ]);
    let (key, nonce) = hybrid_seed_material(&exporter, &shared)?;
    let key = Wiped(key);
    let nonce = Wiped(nonce);
    let expiry_bytes = offer.expires.to_be_bytes();
    let mut seed_plain = frame(&[chain, &expiry_bytes]);
    let seed_ct = aes_gcm_seal(&key, &nonce, &seed_plain, &aad);
    wipe(&mut seed_plain);
    let seed_ct = seed_ct?;
    let mut sealed = Vec::with_capacity(KEY_SIZE + MLKEM_CIPHERTEXT_SIZE + seed_ct.len());
    sealed.extend_from_slice(&enc);
    sealed.extend_from_slice(&mlkem_ct);
    sealed.extend_from_slice(&seed_ct);
    Ok(sealed)
}

fn hpke_auth_export(
    recipient_private: &[u8; KEY_SIZE],
    sender_public: &[u8; KEY_SIZE],
    enc: &[u8; KEY_SIZE],
    info: &[u8],
) -> Result<[u8; KEY_SIZE], CryptoError> {
    let shared = Wiped(hpke_auth_recipient(recipient_private, sender_public, enc)?);
    let schedule = hpke_key_schedule(&HPKE_SUITE_ID, HPKE_MODE_AUTH, &shared, info)?;
    hpke_export(&HPKE_SUITE_ID, &schedule.exporter_secret, PAIRING_EXPORTER_CONTEXT)
}

fn hpke_auth_export_enc(
    recipient_public: &[u8; KEY_SIZE],
    sender_private: &[u8; KEY_SIZE],
    info: &[u8],
) -> Result<([u8; KEY_SIZE], [u8; KEY_SIZE]), CryptoError> {
    let ephemeral_private = Wiped(random_bytes::<KEY_SIZE>());
    let (enc, shared) = hpke_auth_sender(recipient_public, sender_private, &ephemeral_private)?;
    let shared = Wiped(shared);
    let schedule = hpke_key_schedule(&HPKE_SUITE_ID, HPKE_MODE_AUTH, &shared, info)?;
    let exporter = hpke_export(&HPKE_SUITE_ID, &schedule.exporter_secret, PAIRING_EXPORTER_CONTEXT)?;
    Ok((enc, exporter))
}

fn hybrid_seed_material(
    exporter: &[u8; KEY_SIZE],
    mlkem_shared: &[u8; KEY_SIZE],
) -> Result<([u8; KEY_SIZE], [u8; NONCE_SIZE]), CryptoError> {
    let mut ikm = Wiped([0u8; KEY_SIZE * 2]);
    ikm[..KEY_SIZE].copy_from_slice(exporter);
    ikm[KEY_SIZE..].copy_from_slice(mlkem_shared);
    let prk = Wiped(hkdf_extract(b"yank-sync/1/pairing-hybrid", &ikm[..]));
    let okm = Wiped(hkdf_expand(
        &prk,
        &frame(&[b"yank-sync/1/pairing-seed-key"]),
        HYBRID_OKM_LEN,
    )?);
    Ok((
        slice_to_array(&okm[..KEY_SIZE])?,
        slice_to_array(&okm[KEY_SIZE..HYBRID_OKM_LEN])?,
    ))
}

fn seed_from_plaintext(plaintext: &[u8], now_seconds: u64) -> Result<Vec<u8>, CryptoError> {
    let mut inner = read_frame(plaintext, 2)?;
    if !is_key_chain_size(inner[0].len()) || inner[1].len() != EXPIRY_SIZE {
        return Err(CryptoError::InvalidLength);
    }
    let expiry_bytes: [u8; EXPIRY_SIZE] = slice_to_array(&inner[1])?;
    if now_seconds >= u64::from_be_bytes(expiry_bytes) {
        return Err(CryptoError::PairingExpired);
    }
    Ok(inner.swap_remove(0))
}

fn mlkem_works() -> bool {
    static FLAG: OnceLock<bool> = OnceLock::new();
    *FLAG.get_or_init(probe_mlkem)
}

fn xwing_works() -> bool {
    static FLAG: OnceLock<bool> = OnceLock::new();
    *FLAG.get_or_init(probe_xwing)
}

fn probe_mlkem() -> bool {
    let (dk, ek) = MlKem768::generate_keypair();
    let (ct, sent) = ek.encapsulate();
    let opened = dk.decapsulate(&ct);
    sent.as_slice() == opened.as_slice()
        && ek.to_bytes().as_slice().len() == MLKEM_PUBLIC_SIZE
        && ct.as_slice().len() == MLKEM_CIPHERTEXT_SIZE
}

fn probe_xwing() -> bool {
    let (dk, ek) = XWingKem::generate_keypair();
    if ek.to_bytes().as_slice().len() != XWING_PUBLIC_SIZE {
        return false;
    }
    let info = b"yank-sync/1/probe".as_slice();
    let message = b"probe".as_slice();
    let Ok((enc, ciphertext)) = xwing_hpke_seal(&ek, info, message) else {
        return false;
    };
    if enc.len() != XWING_ENCAP_SIZE {
        return false;
    }
    xwing_hpke_open_key(&dk, info, &enc, &ciphertext).ok().as_deref() == Some(message)
}

fn mlkem_keypair(
    seed: &[u8; MLKEM_SEED_SIZE],
) -> (
    ml_kem::ml_kem_768::DecapsulationKey,
    ml_kem::ml_kem_768::EncapsulationKey,
) {
    let seed = MlKemSeed::from(*seed);
    MlKem768::from_seed(&seed)
}

fn mlkem_public_key(seed: &[u8; MLKEM_SEED_SIZE]) -> Result<Vec<u8>, CryptoError> {
    if !mlkem_works() {
        return Err(CryptoError::InvalidKey);
    }
    let (_dk, ek) = mlkem_keypair(seed);
    Ok(ek.to_bytes().as_slice().to_vec())
}

fn mlkem_decapsulate(
    seed: &[u8; MLKEM_SEED_SIZE],
    ciphertext: &[u8],
) -> Result<[u8; KEY_SIZE], CryptoError> {
    if ciphertext.len() != MLKEM_CIPHERTEXT_SIZE {
        return Err(CryptoError::InvalidLength);
    }
    let (dk, _ek) = mlkem_keypair(seed);
    let shared = dk
        .decapsulate_slice(ciphertext)
        .map_err(|_| CryptoError::DecryptionFailed)?;
    slice_to_array(shared.as_slice())
}

fn mlkem_encapsulate(public_key: &[u8]) -> Result<([u8; KEY_SIZE], Vec<u8>), CryptoError> {
    if public_key.len() != MLKEM_PUBLIC_SIZE || !mlkem_works() {
        return Err(CryptoError::InvalidKey);
    }
    let ek = <ml_kem::ml_kem_768::EncapsulationKey as TryKeyInit>::new_from_slice(public_key)
        .map_err(|_| CryptoError::InvalidKey)?;
    let (ct, shared) = ek.encapsulate();
    Ok((slice_to_array(shared.as_slice())?, ct.as_slice().to_vec()))
}

fn xwing_public_key(seed: &[u8; KEY_SIZE]) -> Result<Vec<u8>, CryptoError> {
    if !xwing_works() {
        return Err(CryptoError::InvalidKey);
    }
    let dk = XWingDecapsulationKey::from(*seed);
    Ok(dk.encapsulation_key().to_bytes().as_slice().to_vec())
}

fn xwing_public_key_parses(bytes: &[u8]) -> bool {
    bytes.len() == XWING_PUBLIC_SIZE && XWingEncapsulationKey::try_from(bytes).is_ok()
}

fn xwing_hpke_open(
    seed: &[u8; KEY_SIZE],
    info: &[u8],
    enc: &[u8],
    ciphertext: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    let dk = XWingDecapsulationKey::from(*seed);
    xwing_hpke_open_key(&dk, info, enc, ciphertext)
}

fn xwing_hpke_open_key(
    dk: &XWingDecapsulationKey,
    info: &[u8],
    enc: &[u8],
    ciphertext: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    if enc.len() != XWING_ENCAP_SIZE || ciphertext.len() < TAG_SIZE {
        return Err(CryptoError::InvalidLength);
    }
    let shared = dk
        .decapsulate_slice(enc)
        .map_err(|_| CryptoError::DecryptionFailed)?;
    let shared_secret = Wiped(slice_to_array(shared.as_slice())?);
    let schedule = hpke_key_schedule(&XWING_HPKE_SUITE_ID, HPKE_MODE_BASE, &shared_secret, info)?;
    aes_gcm_open(&schedule.key, &schedule.base_nonce, ciphertext, &[])
}

fn xwing_hpke_seal(
    ek: &XWingEncapsulationKey,
    info: &[u8],
    plaintext: &[u8],
) -> Result<(Vec<u8>, Vec<u8>), CryptoError> {
    let (ct, shared) = ek.encapsulate();
    let shared_secret = Wiped(slice_to_array(shared.as_slice())?);
    let schedule = hpke_key_schedule(&XWING_HPKE_SUITE_ID, HPKE_MODE_BASE, &shared_secret, info)?;
    let ciphertext = aes_gcm_seal(&schedule.key, &schedule.base_nonce, plaintext, &[])?;
    Ok((ct.as_slice().to_vec(), ciphertext))
}

fn acceptable_inbox_x25519(public_key: &[u8; KEY_SIZE]) -> bool {
    let scalar = [0x42u8; KEY_SIZE];
    x25519_shared_secret(&scalar, public_key).is_ok()
}

fn encode_inbox_key_record(keys: &AccountKeys) -> Result<Vec<u8>, CryptoError> {
    let x25519 = keys.inbox_public_key();
    let mut raw = Vec::with_capacity(1 + KEY_SIZE + 2 + XWING_PUBLIC_SIZE + 2);
    raw.push(PROTOCOL_VERSION);
    raw.extend_from_slice(&x25519);
    if xwing_works() {
        let xwing = xwing_public_key(&keys.xwing_seed)?;
        raw.extend_from_slice(&(XWING_PUBLIC_SIZE as u16).to_be_bytes());
        raw.extend_from_slice(&xwing);
    } else {
        raw.extend_from_slice(&0u16.to_be_bytes());
    }
    raw.extend_from_slice(&0u16.to_be_bytes());
    parse_inbox_key_record(&raw)?;
    Ok(raw)
}

fn parse_inbox_key_record(raw: &[u8]) -> Result<(), CryptoError> {
    if raw.first() != Some(&PROTOCOL_VERSION) || raw.len() < 1 + KEY_SIZE + 4 {
        return Err(CryptoError::InvalidFrame);
    }
    let x25519: [u8; KEY_SIZE] = slice_to_array(&raw[1..1 + KEY_SIZE])?;
    if !acceptable_inbox_x25519(&x25519) {
        return Err(CryptoError::InvalidKey);
    }
    let kem_len = u16::from_be_bytes([raw[1 + KEY_SIZE], raw[1 + KEY_SIZE + 1]]) as usize;
    if kem_len != 0 && kem_len != XWING_PUBLIC_SIZE {
        return Err(CryptoError::InvalidLength);
    }
    let mut offset = 1 + KEY_SIZE + 2;
    if raw.len() < offset + kem_len + 2 {
        return Err(CryptoError::InvalidFrame);
    }
    if kem_len == XWING_PUBLIC_SIZE {
        let key = &raw[offset..offset + kem_len];
        if !xwing_works() || !xwing_public_key_parses(key) {
            return Err(CryptoError::InvalidKey);
        }
        offset += kem_len;
    }
    let count = u16::from_be_bytes([raw[offset], raw[offset + 1]]);
    offset += 2;
    if count != 0 || offset != raw.len() {
        return Err(CryptoError::InvalidFrame);
    }
    Ok(())
}

fn slice_to_array<const N: usize>(slice: &[u8]) -> Result<[u8; N], CryptoError> {
    slice.try_into().map_err(|_| CryptoError::InvalidLength)
}

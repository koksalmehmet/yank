// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

pub mod client;
pub mod crypto;
pub mod fields;
pub mod key_chain;
pub mod links;
pub mod models;
pub mod notices;
pub mod pairing;
pub mod reseal;
pub mod rotation;
pub mod saved;
pub mod secret_store;

use crate::config::RetentionDays;
use crate::storage::{
    ClipItem, ClipKind, DirtyNotice, PulledSaved, SavedKind, StoredSaved, SnippetItem, Storage, SyncRetryRecord,
    now_millis, snippet_differs_from_remote,
};
use crate::sync::notices::NoticeEntry;
use crate::sync::saved::{
    FILE_CONTENT, FILE_TEXT, FILE_TRANSCRIPT, KIND_NOTE, KIND_PAGE, MAX_NOTE_BYTES, MAX_PAGE_TEXT_BYTES,
    MAX_TRANSCRIPT_BYTES, SavedRecord, floor_char_boundary, is_web_address,
};
use crate::sync::client::{SealedSource, SyncApiError, SyncClient};
use crate::sync::crypto::{
    AccountKeys, CryptoError, FILE_CHUNK_SIZE, FIXED_RECORD_ID, FIXED_RECORD_ID_HEX, FileDescriptor, FileOpener,
    FileSealer, ID_SIZE,
    InboxPlaintext, InboxSave, KEY_SIZE, OpenedPairingRequest, PROTOCOL_VERSION, PairingOffer, PushNotice,
    PairingRequestState, SealedRecord, SharePayload, create_pairing_offer, create_pairing_request,
    create_pairing_response, decode_recovery_key, derive_account_keys, describe_file, device_ref, encode_recovery_key,
    inbox_attachment_id, is_pairing2, open_file, open_inbox_item, open_pairing_request_for_offer,
    open_pairing_response, open_record, open_record_for_account, open_recovery_blob, pairing_code_capability,
    recovery_keys, seal_file, seal_push_notice, seal_record, seal_share, sealed_file_size, sha256,
};
use crate::sync::models::{
    AccountMarker, ClipAnnotationClocks, ClipSourceWire, ClipWire, DeviceField, DeviceRecordWire,
    BROWSER_SAVE_TOKEN_NAME, EMAIL_TOKEN_KIND, EMAIL_TOKEN_NAME, InboxToken, LiveClipWire, RecordEnvelope, RemoteRecord,
    SHARE_LINK_DAYS, ServerDeviceList, ServerInfo, SettingsWire, SnippetFieldWire, SnippetWire,
    WEBHOOK_TOKEN_KIND, WEBHOOK_TOKEN_NAME, to_millis,
};
use crate::sync::secret_store::SecretStoreError;
use base64::{
    Engine as _,
    engine::general_purpose::{STANDARD as BASE64_STANDARD, URL_SAFE_NO_PAD},
};
use futures_util::StreamExt;
use std::collections::{BTreeMap, HashSet};
use std::fmt;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};
use tokio::io::{AsyncSeekExt, AsyncWriteExt};

const INLINE_TEXT_LIMIT: usize = 50_000;
const PREVIEW_CHARS: usize = 500;
const CONFLICT_RETRIES: usize = 3;
/// The largest history limit that builds before "Keep clips for" understand. The count limit is no longer chosen.
const PUBLISHED_HISTORY_LIMIT: i64 = 1000;
const KNOWN_HISTORY_LIMITS: [i64; 3] = [100, 500, 1000];
const MINUTES_PER_DAY: i64 = 24 * 60;
const SETTINGS_COLLECTION: &str = "settings";
const NOTICES_COLLECTION: &str = "notices";
const SAVED_COLLECTION: &str = "saved";
const IOS_PLATFORM: &str = "iOS";
/// The attachment of a saved page that holds its readable text.
const PAGE_TEXT_ATTACHMENT_NAME: &str = "page.txt";
const MAX_PAGE_TITLE_CHARS: usize = 256;
const SETTINGS_KNOWN_KEYS: [&str; 4] = ["historyLimit", "retentionMinutes", "retentionDays", "updatedAt"];
const DEVICE_NAME_MAX_BYTES: usize = 64;
const SECONDS_PER_DAY: i64 = 24 * 60 * 60;
const DEVICES_CURSOR_START: &str = "clips/ffffffffffffffffffffffffffffffff";
const EMAIL_INTAKE_PATH: &str = "/v1/inbox/email";
const SEND_KEY_PREFIX: &str = "yank-send-key-1:";

/// What the "Send to Yank by email" switch shows once, right after it makes its tokens.
#[derive(Debug, Clone)]
pub struct EmailKeys {
    pub address: String,
    pub email_token: String,
    pub send_key: String,
}

#[derive(Debug)]
pub enum SyncError {
    Crypto(CryptoError),
    Api(SyncApiError),
    NoAccountForRecoveryKey,
    PairingAlreadyUsed,
    PairingResponseConflict,
    PairingOtherServer,
    RecordTooLarge,
    FileTooLarge,
    IncompleteClip(String),
    Serialization(String),
    Database(rusqlite::Error),
    SecretStore(SecretStoreError),
    KeyChain(&'static str),
    /// A file on this computer could not be read or written.
    FileIo(String),
}

impl fmt::Display for SyncError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Crypto(err) => write!(f, "{err}"),
            Self::Api(err) => write!(f, "{err}"),
            Self::NoAccountForRecoveryKey => {
                f.write_str("no account was found for that recovery key on this server")
            }
            Self::PairingAlreadyUsed => {
                f.write_str("this pairing code was already used for another device")
            }
            Self::PairingResponseConflict => {
                f.write_str("pairing response did not match — start pairing again")
            }
            Self::PairingOtherServer => f.write_str("That code is for a different server."),
            Self::RecordTooLarge => f.write_str("record exceeds the server size limit"),
            Self::FileTooLarge => f.write_str("file exceeds the server size limit"),
            Self::IncompleteClip(msg) => write!(f, "incomplete clip content: {msg}"),
            Self::Serialization(msg) => write!(f, "sync record encoding error: {msg}"),
            Self::Database(err) => write!(f, "sync database error: {err}"),
            Self::SecretStore(err) => write!(f, "{err}"),
            Self::KeyChain(msg) => f.write_str(msg),
            Self::FileIo(msg) => write!(f, "could not read or write a file: {msg}"),
        }
    }
}

impl std::error::Error for SyncError {}

impl SyncError {
    /// The server refused a write because the account is full.
    pub fn is_out_of_space(&self) -> bool {
        matches!(self, Self::Api(err) if err.is_out_of_space())
    }
}

impl From<CryptoError> for SyncError {
    fn from(value: CryptoError) -> Self {
        Self::Crypto(value)
    }
}

impl From<SyncApiError> for SyncError {
    fn from(value: SyncApiError) -> Self {
        Self::Api(value)
    }
}

impl From<SecretStoreError> for SyncError {
    fn from(value: SecretStoreError) -> Self {
        Self::SecretStore(value)
    }
}

impl From<rusqlite::Error> for SyncError {
    fn from(value: rusqlite::Error) -> Self {
        Self::Database(value)
    }
}

#[derive(Debug, Clone)]
pub struct SyncSession {
    pub client: SyncClient,
    pub keys: AccountKeys,
    pub device_id: [u8; ID_SIZE],
    pub device_name: String,
    pub server_info: ServerInfo,
    pub pending_setup: bool,
    reported_unopenable_inbox: Arc<Mutex<HashSet<String>>>,
}

/// Where a device that is joining an account has got to.
#[derive(Debug)]
pub enum PairingJoin {
    Waiting,
    /// The other device answered. Both devices show these six digits, and the person compares them.
    Check(String),
    Joined(Box<SyncSession>),
}

#[derive(Debug, Clone)]
pub struct SyncedDevice {
    pub id: [u8; ID_SIZE],
    pub id_hex: String,
    pub name: String,
    pub platform: String,
    pub changed_at: u64,
    pub request_hash: Option<[u8; KEY_SIZE]>,
}

/// The settings record as the server holds it.
#[derive(Debug, Clone)]
pub struct RemoteRetention {
    pub json: String,
    pub position: u64,
    pub updated_at: i64,
    /// The choice, when the record names a history limit this build knows and a window.
    pub days: Option<u32>,
}

#[derive(Debug, Clone)]
pub struct SyncPullOutcome {
    pub clips: Vec<ClipItem>,
    pub retention: Option<RemoteRetention>,
    pub snippets: Vec<SnippetItem>,
    pub devices: Vec<SyncedDevice>,
    /// Notices from the server with the position of each record.
    pub notices: Vec<(NoticeEntry, u64)>,
    pub saved: Vec<PulledSaved>,
    pub failed_retries: Vec<SyncRetryRecord>,
    pub inbox_arrivals: usize,
    pub inbox_needs_device: usize,
    pub next_bookmark: u64,
    pub more: bool,
}

#[derive(Debug)]
enum DecodeResult<T> {
    Ready(T),
    Failed(String),
}

pub const SEPARATE_WEB_CLIENT_HOST_ERROR: &str =
    "Web client address must use a separate hostname outside your sync server’s domain.";

fn normalized_host(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let rest = match trimmed.split_once("://") {
        Some((_, after)) => after,
        None => trimmed,
    };
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    let host_port = authority.rsplit('@').next().unwrap_or(authority);
    let host = if let Some(after_open) = host_port.strip_prefix('[') {
        after_open.split(']').next().unwrap_or("")
    } else {
        host_port.split(':').next().unwrap_or("")
    };
    host.trim_end_matches('.').to_ascii_lowercase()
}

pub fn api_host_covered_by_client(web_client_origin: &str, server_address: &str) -> bool {
    let client_host = normalized_host(web_client_origin);
    let api_host = normalized_host(server_address);
    if client_host.is_empty() || api_host.is_empty() {
        return false;
    }
    api_host == client_host
        || api_host
            .strip_suffix(&client_host)
            .is_some_and(|prefix| prefix.ends_with('.'))
}

pub fn strip_default_port(address: &str) -> String {
    let trimmed = address.trim().trim_end_matches('/');
    if let Some(stripped) = trimmed.strip_suffix(":443")
        && stripped.starts_with("https://")
    {
        return stripped.to_string();
    }
    if let Some(stripped) = trimmed.strip_suffix(":80")
        && stripped.starts_with("http://")
    {
        return stripped.to_string();
    }
    trimmed.to_string()
}

fn percent_encode_component(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for byte in input.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'~') {
            out.push(byte as char);
        } else {
            use std::fmt::Write;
            let _ = write!(&mut out, "%{byte:02X}");
        }
    }
    out
}

pub fn now_unix_seconds() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

pub async fn revoke_on_disconnect(
    server_address: &str,
    account_id_hex: &str,
    client: Option<SyncClient>,
) {
    if account_id_hex.is_empty() {
        return;
    }
    let client = match client {
        Some(client) => client,
        None => {
            if server_address.is_empty() {
                return;
            }
            match SyncClient::new(server_address) {
                Ok(client) => client,
                Err(_) => return,
            }
        }
    };
    client.revoke_own_grant(account_id_hex).await;
}

impl SyncSession {
    pub fn from_chain(
        server_address: &str,
        chain: &[u8],
        device_id: [u8; ID_SIZE],
        device_name: String,
    ) -> Result<Self, SyncError> {
        let client = SyncClient::new(server_address)?;
        client.remember_device_name(&device_name);
        let keys = derive_account_keys(chain)?;
        Ok(Self {
            client,
            keys,
            device_id,
            device_name,
            server_info: ServerInfo::default(),
            pending_setup: false,
            reported_unopenable_inbox: Arc::new(Mutex::new(HashSet::new())),
        })
    }

    pub fn account_scope(&self) -> String {
        format!("{}::{}", self.client.base_url(), self.keys.account_header())
    }

    pub fn account_id_hex(&self) -> String {
        self.keys.account_header()
    }

    pub fn server_address(&self) -> &str {
        self.client.base_url()
    }

    pub async fn revoke_own_grant(&self) {
        self.client
            .revoke_own_grant(&self.keys.account_header())
            .await;
    }

    pub fn recovery_key(&self) -> String {
        encode_recovery_key(&self.keys.seed)
    }

    pub async fn list_devices(&self) -> Result<ServerDeviceList, SyncError> {
        Ok(self.client.list_devices(&self.keys).await?)
    }

    pub async fn list_inbox_tokens(&self) -> Result<Vec<InboxToken>, SyncError> {
        Ok(self.client.list_inbox_tokens(&self.keys).await?.tokens)
    }

    /// Makes the email token and the webhook token, or neither: a half-made pair is removed again.
    pub async fn turn_on_email(&self) -> Result<EmailKeys, SyncError> {
        let email = self
            .client
            .create_inbox_token(&self.keys, EMAIL_TOKEN_NAME, EMAIL_TOKEN_KIND)
            .await?;
        let webhook = match self
            .client
            .create_inbox_token(&self.keys, WEBHOOK_TOKEN_NAME, WEBHOOK_TOKEN_KIND)
            .await
        {
            Ok(webhook) => webhook,
            Err(err) => {
                if let Err(undo) = self.client.delete_inbox_token(&self.keys, &email.id).await {
                    eprintln!("yank: could not remove the half-made email token: {undo}");
                }
                return Err(err.into());
            }
        };
        Ok(EmailKeys {
            address: format!("{}{EMAIL_INTAKE_PATH}", strip_default_port(self.server_address())),
            email_token: email.token,
            send_key: self.send_key(&webhook.token, WEBHOOK_TOKEN_NAME),
        })
    }

    /// What a sender holds to post sealed items into this account's inbox.
    fn send_key(&self, token: &str, name: &str) -> String {
        let send_key = serde_json::json!({
            "server": strip_default_port(self.server_address()),
            "account": self.keys.account_header(),
            "token": token,
            "name": name,
            "kind": WEBHOOK_TOKEN_KIND,
            "inboxKey": URL_SAFE_NO_PAD.encode(self.keys.inbox_public_key()),
        });
        format!("{SEND_KEY_PREFIX}{}", URL_SAFE_NO_PAD.encode(send_key.to_string()))
    }

    /// Makes the token the browser extension saves with. Returns its send key, which is shown once.
    pub async fn turn_on_browser_save(&self) -> Result<String, SyncError> {
        let token = self
            .client
            .create_inbox_token(&self.keys, BROWSER_SAVE_TOKEN_NAME, WEBHOOK_TOKEN_KIND)
            .await?;
        Ok(self.send_key(&token.token, BROWSER_SAVE_TOKEN_NAME))
    }

    /// Removes the token the switch made and no others.
    pub async fn turn_off_browser_save(&self) -> Result<(), SyncError> {
        for token in self.list_inbox_tokens().await? {
            if token.is_browser_save_token() {
                self.client.delete_inbox_token(&self.keys, &token.id).await?;
            }
        }
        Ok(())
    }

    /// Removes the switch's own tokens and no others.
    pub async fn turn_off_email(&self) -> Result<(), SyncError> {
        for token in self.list_inbox_tokens().await? {
            if token.is_email_switch_token() {
                self.client.delete_inbox_token(&self.keys, &token.id).await?;
            }
        }
        Ok(())
    }

    pub async fn revoke_token(&self, id: &str) -> Result<(), SyncError> {
        Ok(self.client.delete_inbox_token(&self.keys, id).await?)
    }

    pub async fn refresh_server_info(&mut self) -> Result<ServerInfo, SyncError> {
        let info = self.client.get_info().await?;
        if !info.versions.contains(&PROTOCOL_VERSION) {
            return Err(SyncError::Crypto(CryptoError::InvalidVersion));
        }
        self.server_info = info.clone();
        Ok(info)
    }

    pub async fn create_new_account(
        server_address: &str,
        enrol_token: &str,
        device_id: [u8; ID_SIZE],
        device_name: String,
        chain: &[u8],
    ) -> Result<Self, SyncError> {
        let mut session = Self::from_chain(server_address, chain, device_id, device_name)?;
        let _ = session.refresh_server_info().await;
        match session.client.create_account(&session.keys, enrol_token).await {
            Ok(()) => Ok(session),
            Err(SyncApiError::Accepted(err)) => {
                eprintln!("yank: account was accepted but the grant was not stored: {err}");
                session.pending_setup = true;
                Ok(session)
            }
            Err(err) => Err(SyncError::Api(err)),
        }
    }

    /// Signs in on a new device with the recovery key. An account with recovery data of its own hands out its key
    /// chain, sealed to the recovery key, and admits the device at once on the recovery proof. An account made
    /// before that, whose recovery key is its first key, signs in as it always did.
    pub async fn join_with_recovery_key(
        server_address: &str,
        recovery_key: &str,
        device_id: [u8; ID_SIZE],
        device_name: String,
    ) -> Result<Self, SyncError> {
        let recovery = decode_recovery_key(recovery_key)?;
        let recovered = recovery_keys(&recovery)?;
        let stored = SyncClient::new(server_address)?
            .fetch_recovery_blob(&URL_SAFE_NO_PAD.encode(recovered.handle))
            .await?;
        let mut session = match &stored {
            Some(stored) => {
                let blob = URL_SAFE_NO_PAD
                    .decode(&stored.blob)
                    .map_err(|_| SyncError::NoAccountForRecoveryKey)?;
                let chain = open_recovery_blob(&blob, &recovered)?;
                Self::from_chain(server_address, &chain, device_id, device_name)?
            }
            None => Self::from_chain(server_address, &recovery, device_id, device_name)?,
        };
        let _ = session.refresh_server_info().await;
        let signed_in = if stored.is_some() {
            let mut proof_keys = session.keys.clone();
            proof_keys.authority_key = recovered.authority_private;
            session.client.sign_in_with_recovery(&proof_keys).await
        } else {
            session.client.sign_in(&session.keys).await
        };
        signed_in.map_err(recovery_sign_in_error)?;
        if let Err(err) = session.verify_account_marker().await {
            let _ = secret_store::delete_grant(&session.account_id_hex()).await;
            return Err(err);
        }
        session.register_inbox_key().await?;
        session.publish_device_record(None).await?;
        Ok(session)
    }

    pub async fn start_pairing_join(
        server_address: &str,
        pairing_code: &str,
        device_name: &str,
    ) -> Result<PairingRequestState, SyncError> {
        let client = SyncClient::new(server_address)?;
        let now = now_unix_seconds();
        let state = if is_pairing2(pairing_code_capability(pairing_code)?) {
            pairing::create_hello(&client, pairing_code, device_name, now).await?
        } else {
            create_pairing_request(pairing_code, client.base_url(), now)?
        };
        client
            .post_pairing_request(&hex::encode(state.keys.pairing_id), &state.message)
            .await?;
        Ok(state)
    }

    pub async fn poll_pairing_join(
        request: &PairingRequestState,
        device_id: [u8; ID_SIZE],
        device_name: String,
    ) -> Result<PairingJoin, SyncError> {
        let now = now_unix_seconds();
        if now >= request.expires {
            return Err(SyncError::Crypto(CryptoError::PairingExpired));
        }
        let client = SyncClient::new(&request.server_address)?;
        let messages = client
            .fetch_pairing_messages(&hex::encode(request.keys.pairing_id), "response")
            .await?;
        if now_unix_seconds() >= request.expires {
            return Err(SyncError::Crypto(CryptoError::PairingExpired));
        }
        let mut raw = Vec::with_capacity(messages.len());
        for encoded in &messages {
            raw.push(
                URL_SAFE_NO_PAD
                    .decode(encoded)
                    .map_err(|_| SyncError::PairingResponseConflict)?,
            );
        }
        let chain = if is_pairing2(request.capability) {
            match pairing::read_hello_answer(request, &raw)? {
                pairing::HelloAnswer::Waiting => return Ok(PairingJoin::Waiting),
                pairing::HelloAnswer::Check(digits) => return Ok(PairingJoin::Check(digits)),
                pairing::HelloAnswer::Seed(chain) => chain,
            }
        } else {
            match raw.as_slice() {
                [] => return Ok(PairingJoin::Waiting),
                [response] => open_pairing_response(response, request, now_unix_seconds())?,
                _ => return Err(SyncError::PairingResponseConflict),
            }
        };
        let session = Self::finish_join(request, &chain, device_id, device_name).await?;
        Ok(PairingJoin::Joined(Box::new(session)))
    }

    /// Signs in with the key chain a pairing delivered, checks that it opens the account and publishes this device.
    async fn finish_join(
        request: &PairingRequestState,
        chain: &[u8],
        device_id: [u8; ID_SIZE],
        device_name: String,
    ) -> Result<Self, SyncError> {
        let mut session = Self::from_chain(&request.server_address, chain, device_id, device_name)?;
        let _ = session.refresh_server_info().await;
        session
            .client
            .sign_in(&session.keys)
            .await
            .map_err(recovery_sign_in_error)?;
        if let Err(err) = session.verify_account_marker().await {
            let _ = secret_store::delete_grant(&session.account_id_hex()).await;
            return Err(err);
        }
        session.register_inbox_key().await?;
        session
            .publish_device_record(Some(&request.request_hash))
            .await?;
        Ok(session)
    }

    pub fn create_add_device_offer(&self) -> Result<PairingOffer, SyncError> {
        Ok(create_pairing_offer(
            self.client.base_url(),
            now_unix_seconds(),
            self.server_info.supports_pairing_2(),
        )?)
    }

    /// Approves a matching pairing request, persisting the consumed offer and exact sealed response.
    pub async fn approve_pairing_confirmation(
        &self,
        offer: &PairingOffer,
        typed_confirmation: &str,
        db_path: &Path,
    ) -> Result<Option<[u8; KEY_SIZE]>, SyncError> {
        let now = now_unix_seconds();
        if now >= offer.expires {
            return Err(SyncError::Crypto(CryptoError::PairingExpired));
        }
        let pairing_id_hex = hex::encode(offer.keys.pairing_id);

        let normalized_input = normalize_code_input(typed_confirmation);
        let messages = self
            .client
            .fetch_pairing_messages(&pairing_id_hex, "request")
            .await?;
        if now_unix_seconds() >= offer.expires {
            return Err(SyncError::Crypto(CryptoError::PairingExpired));
        }

        let mut matched: Option<OpenedPairingRequest> = None;
        for encoded in messages {
            let Ok(raw) = URL_SAFE_NO_PAD.decode(&encoded) else {
                continue;
            };
            let Ok(opened) = open_pairing_request_for_offer(offer, &raw) else {
                continue;
            };
            if normalize_code_input(&opened.confirmation) == normalized_input {
                matched = Some(opened);
                break;
            }
        }
        let Some(opened) = matched else {
            return Ok(None);
        };
        self.require_current_chain().await?;
        let response = self.claim_pairing_response(
            offer,
            &opened.recipient_public,
            &opened.mlkem_public,
            &opened.request_hash,
            db_path,
        )?;
        self.post_claimed_response(offer, &response).await?;
        Ok(Some(opened.request_hash))
    }

    /// Records the code as used for exactly one new device and returns the sealed key chain for it. Asking again
    /// for the same device returns the same bytes; asking for another device is refused.
    fn claim_pairing_response(
        &self,
        offer: &PairingOffer,
        recipient_public: &[u8; KEY_SIZE],
        mlkem_public: &[u8],
        request_hash: &[u8; KEY_SIZE],
        db_path: &Path,
    ) -> Result<Vec<u8>, SyncError> {
        let now = now_unix_seconds();
        if now >= offer.expires {
            return Err(SyncError::Crypto(CryptoError::PairingExpired));
        }
        let pairing_id_hex = hex::encode(offer.keys.pairing_id);
        let scope = self.account_scope();
        let req_hash_hex = hex::encode(request_hash);
        let store = Storage::open(db_path)
            .map_err(|err| SyncError::Serialization(format!("database error: {err}")))?;
        let _ = store.prune_expired_pairing_offers(now);

        if let Some(claimed) = store
            .get_claimed_pairing_offer(&pairing_id_hex, &scope)
            .map_err(|err| SyncError::Serialization(err.to_string()))?
        {
            if claimed.expires_at <= now {
                return Err(SyncError::Crypto(CryptoError::PairingExpired));
            }
            if claimed.request_hash_hex != req_hash_hex {
                return Err(SyncError::PairingAlreadyUsed);
            }
            return URL_SAFE_NO_PAD
                .decode(&claimed.response_b64)
                .map_err(|_| SyncError::Serialization("corrupt saved pairing response".to_string()));
        }
        let created = create_pairing_response(
            offer,
            recipient_public,
            mlkem_public,
            request_hash,
            &self.keys.chain,
        )?;
        store
            .claim_pairing_offer(
                &pairing_id_hex,
                &scope,
                offer.expires,
                &req_hash_hex,
                &URL_SAFE_NO_PAD.encode(&created),
            )
            .map_err(|err| SyncError::Serialization(err.to_string()))?;
        Ok(created)
    }

    async fn post_claimed_response(
        &self,
        offer: &PairingOffer,
        response: &[u8],
    ) -> Result<(), SyncError> {
        if now_unix_seconds() >= offer.expires {
            return Err(SyncError::Crypto(CryptoError::PairingExpired));
        }
        self.client
            .post_pairing_response(&hex::encode(offer.keys.pairing_id), response)
            .await?;
        Ok(())
    }

    /// Every record of the `devices` collection, oldest page first.
    async fn fetch_device_records(&self) -> Result<Vec<RemoteRecord>, SyncError> {
        let mut records = Vec::new();
        let mut cursor = DEVICES_CURSOR_START.to_string();
        loop {
            let page = self
                .client
                .list_records(&self.keys, Some(cursor.as_str()))
                .await?;
            let mut previous = cursor.clone();
            let mut reached_other = false;
            for entry in &page.records {
                let current = format!("{}/{}", entry.collection, entry.id);
                if current <= previous {
                    return Err(SyncError::Api(SyncApiError::Decode(
                        "non-monotonic record index".to_string(),
                    )));
                }
                previous = current;
                if entry.collection.as_str() > "devices" {
                    reached_other = true;
                    break;
                }
                if entry.collection != "devices" {
                    continue;
                }
                records.push(
                    self.client
                        .get_record(&self.keys, "devices", &entry.id)
                        .await?,
                );
            }
            if reached_other || !page.more || page.next == cursor {
                return Ok(records);
            }
            cursor = page.next;
        }
    }

    /// Polls the `devices` collection until another device publishes a verified record carrying `request_hash`.
    pub async fn poll_pairing_device_joined(
        &self,
        request_hash: &[u8; KEY_SIZE],
    ) -> Result<Option<SyncedDevice>, SyncError> {
        for rec in self.fetch_device_records().await? {
            if let DecodeResult::Ready(dev) = self.decode_device_record(&rec)
                && dev.id != self.device_id
                && dev.request_hash.as_ref() == Some(request_hash)
            {
                return Ok(Some(dev));
            }
        }
        Ok(None)
    }

    /// Sends an alert to every iPhone and iPad of the account, sealed for each. Returns how many were reached; a
    /// phone that could not be reached does not stop the others.
    pub async fn push_notice_to_phones(
        &self,
        type_name: &str,
        title: &str,
        body: &str,
        notice_id_hex: Option<&str>,
        expires_secs: u64,
    ) -> Result<usize, SyncError> {
        let notice = match notice_id_hex {
            Some(id) => Some(decode_hex_id(id)?),
            None => None,
        };
        let alert = PushNotice {
            type_name,
            title,
            body,
            notice,
            expires: expires_secs,
        };
        let mut reached = 0usize;
        let listed = self.listed_device_hashes().await?;
        for rec in self.fetch_device_records().await? {
            let Some(wire) = self.decode_device_wire(&rec) else {
                continue;
            };
            let (Some(handle), true) = (wire.push_handle.value.as_deref(), wire.platform.value == IOS_PLATFORM)
            else {
                continue;
            };
            let device_id = decode_hex_id(&rec.id)?;
            if device_id == self.device_id {
                continue;
            }
            if let Some(listed) = &listed {
                let request_hash = wire
                    .request_hash
                    .value
                    .as_deref()
                    .and_then(|encoded| decode_device_bytes::<KEY_SIZE>(encoded).ok());
                let is_listed = request_hash.is_some_and(|hash| listed.contains(&hash))
                    || listed.contains(&device_ref(&device_id));
                if !is_listed {
                    continue;
                }
            }
            let payload = seal_push_notice(&alert, &self.keys.account_id, &device_id, &self.keys.push_key)?;
            match self.client.push_notice(&self.keys, handle, &payload).await {
                Ok(()) => reached += 1,
                Err(err) if err.is_fatal_sync() => return Err(SyncError::Api(err)),
                Err(err) => eprintln!("yank: could not alert a phone: {err}"),
            }
        }
        Ok(reached)
    }

    /// The pairing-request hashes and references of the other devices the server lists, on an account that
    /// approves its devices; None on any other account. A removed device stays in the encrypted device list,
    /// so only the server's list says who may still be sent a notice.
    async fn listed_device_hashes(&self) -> Result<Option<Vec<[u8; KEY_SIZE]>>, SyncError> {
        if !self.server_info.rotates_keys() {
            return Ok(None);
        }
        let list = self.client.list_devices(&self.keys).await?;
        if !list.gated {
            return Ok(None);
        }
        Ok(Some(
            list.devices
                .iter()
                .filter(|device| !device.current)
                .filter_map(|device| device.request_hash.as_deref())
                .filter_map(|hash| decode_fixed_b64::<KEY_SIZE>(hash).ok())
                .collect(),
        ))
    }

    pub async fn verify_account_marker(&self) -> Result<(), SyncError> {
        let record = match self
            .client
            .get_record(&self.keys, "account", FIXED_RECORD_ID_HEX)
            .await
        {
            Ok(rec) => rec,
            Err(SyncApiError::Status { status: 404, .. }) => {
                return Err(SyncError::NoAccountForRecoveryKey);
            }
            Err(err) => return Err(SyncError::Api(err)),
        };
        let salt = decode_fixed_b64::<KEY_SIZE>(&record.salt)?;
        let ct = URL_SAFE_NO_PAD
            .decode(&record.ciphertext)
            .map_err(|_| SyncError::NoAccountForRecoveryKey)?;
        let plain = open_record_for_account(
            &salt,
            &ct,
            &self.keys,
            "account",
            &FIXED_RECORD_ID,
        )
        .map_err(|_| SyncError::NoAccountForRecoveryKey)?;
        let marker: AccountMarker =
            serde_json::from_slice(&plain).map_err(|_| SyncError::NoAccountForRecoveryKey)?;
        if marker.v != PROTOCOL_VERSION {
            return Err(SyncError::NoAccountForRecoveryKey);
        }
        Ok(())
    }

    pub async fn complete_account_setup(&mut self) -> Result<(), SyncError> {
        self.write_account_marker().await?;
        self.register_inbox_key().await?;
        self.publish_device_record(None).await?;
        Ok(())
    }

    pub async fn write_account_marker(&self) -> Result<(), SyncError> {
        let json = serde_json::to_vec(&AccountMarker {
            v: PROTOCOL_VERSION,
        })
        .map_err(|err| SyncError::Serialization(err.to_string()))?;
        let sealed = seal_record(
            &json,
            &self.keys.account_id,
            &self.keys.data_key,
            "account",
            &FIXED_RECORD_ID,
        )?;
        match self
            .client
            .put_record(
                &self.keys,
                "account",
                FIXED_RECORD_ID_HEX,
                &sealed.write_salt,
                sealed.ciphertext,
                None,
            )
            .await
        {
            Ok(_) => Ok(()),
            Err(SyncApiError::Status { status: 412, .. }) => self.verify_account_marker().await,
            Err(err) => Err(SyncError::Api(err)),
        }
    }

    pub async fn register_inbox_key(&self) -> Result<(), SyncError> {
        let record = self.keys.inbox_key_record()?;
        match self.client.put_inbox_key(&self.keys, &record).await {
            Ok(()) => Ok(()),
            Err(SyncApiError::Status { status: 409, code, .. }) if code == "inbox-key-downgrade" => {
                Ok(())
            }
            Err(err) => Err(SyncError::Api(err)),
        }
    }

    pub async fn publish_device_record(
        &self,
        request_hash: Option<&[u8; KEY_SIZE]>,
    ) -> Result<u64, SyncError> {
        let now = u64::try_from(now_millis()).unwrap_or(0);
        let id_hex = hex::encode(self.device_id);
        let id_b64 = BASE64_STANDARD.encode(self.device_id);
        let req_hash_b64 = request_hash.map(|h| BASE64_STANDARD.encode(h));

        let mut base_position = None;
        let mut device = DeviceRecordWire {
            v: PROTOCOL_VERSION,
            id: id_b64.clone(),
            name: DeviceField {
                value: self.device_name.clone(),
                changed_at: now,
            },
            platform: DeviceField {
                value: "linux".to_string(),
                changed_at: now,
            },
            push_handle: DeviceField {
                value: None,
                changed_at: now,
            },
            request_hash: DeviceField {
                value: req_hash_b64.clone(),
                changed_at: now,
            },
            receives_clips: None,
        };

        if let Ok(existing) = self.client.get_record(&self.keys, "devices", &id_hex).await {
            base_position = Some(existing.position);
            if let Some(incumbent) = self.decode_device_wire(&existing) {
                device = merge_device_wire(&incumbent, &device, now, req_hash_b64.as_deref());
            }
        }

        for _ in 0..CONFLICT_RETRIES {
            let envelope = RecordEnvelope {
                v: PROTOCOL_VERSION,
                files: BTreeMap::new(),
                item: serde_json::to_value(&device)
                    .map_err(|err| SyncError::Serialization(err.to_string()))?,
            };
            let json = serde_json::to_vec(&envelope)
                .map_err(|err| SyncError::Serialization(err.to_string()))?;
            let sealed = seal_record(
                &json,
                &self.keys.account_id,
                &self.keys.data_key,
                "devices",
                &self.device_id,
            )?;
            match self
                .client
                .put_record(
                    &self.keys,
                    "devices",
                    &id_hex,
                    &sealed.write_salt,
                    sealed.ciphertext,
                    base_position,
                )
                .await
            {
                Ok(pos) => return Ok(pos),
                Err(SyncApiError::Status {
                    status: 412,
                    conflict_record,
                    ..
                }) => {
                    if let Some(current) = conflict_record {
                        base_position = Some(current.position);
                        if let Some(incumbent) = self.decode_device_wire(&current) {
                            device = merge_device_wire(&incumbent, &device, now, req_hash_b64.as_deref());
                        }
                    } else {
                        base_position = None;
                    }
                }
                Err(err) => return Err(SyncError::Api(err)),
            }
        }
        Err(SyncError::Serialization(
            "too many version conflicts while publishing device record".to_string(),
        ))
    }

    pub async fn upload_clip(&self, id: &str, db_path: &Path) -> Result<(), SyncError> {
        let id_bytes = decode_hex_id(id)?;
        let scope = self.account_scope();
        let store = Storage::open(db_path)?;

        for _ in 0..CONFLICT_RETRIES {
            let Some(clip) = store.clip_for_upload(&scope, id)? else {
                return Ok(());
            };
            if clip.is_deleted() && clip.remote_position.is_none() {
                match self.client.get_record(&self.keys, "clips", id).await {
                    Ok(current) => self.reconcile_clip_record(db_path, &scope, &current).await?,
                    Err(SyncApiError::Status { status: 404, .. }) => {
                        store.release_clip_upload(&scope, id)?;
                        return Ok(());
                    }
                    Err(err) => return Err(err.into()),
                }
                continue;
            }

            let mut new_files = Vec::new();
            let (sealed, files) = match self.seal_clip_upload(&clip, &id_bytes, &mut new_files).await {
                Ok(record) => record,
                Err(err) => {
                    self.cleanup_uploaded_files(&new_files).await;
                    return Err(err);
                }
            };
            let claim = match store.claim_clip_upload(&scope, &clip) {
                Ok(Some(first_attempt)) => first_attempt,
                Ok(None) => {
                    self.cleanup_uploaded_files(&new_files).await;
                    return Ok(());
                }
                Err(err) => {
                    self.cleanup_uploaded_files(&new_files).await;
                    return Err(err.into());
                }
            };

            match self.client.put_record(
                &self.keys, "clips", id, &sealed.write_salt, sealed.ciphertext, clip.remote_position,
            ).await {
                Ok(position) => {
                    if clip.is_deleted() {
                        store.acknowledge_clip_delete(&scope, &clip)?;
                    } else {
                        store.acknowledge_live_clip(&scope, &clip, position, &files)?;
                    }
                    return Ok(());
                }
                Err(SyncApiError::Status { status: 412, conflict_record: Some(current), .. }) => {
                    self.cleanup_uploaded_files(&new_files).await;
                    self.reconcile_clip_record(db_path, &scope, &current).await?;
                }
                Err(err) => {
                    let refused = err.is_record_write_refused()
                        || matches!(&err, SyncApiError::Http(error) if error.is_connect())
                        || matches!(&err, SyncApiError::HeadersUnavailable(_));
                    if refused {
                        if claim {
                            store.release_clip_upload(&scope, id)?;
                        }
                        self.cleanup_uploaded_files(&new_files).await;
                    }
                    return Err(err.into());
                }
            }
        }

        Err(SyncError::Serialization("too many version conflicts while uploading clip".to_string()))
    }

    async fn reconcile_clip_record(
        &self,
        db_path: &Path,
        scope: &str,
        current: &RemoteRecord,
    ) -> Result<(), SyncError> {
        let store = Storage::open(db_path)?;
        let complete = !store.clip_delete_is_explicit(&current.id)?;
        match self.decode_clip_record_with_content(current, complete).await {
            DecodeResult::Ready(remote) => Ok(store.reconcile_clip_conflict(scope, &remote, complete)?),
            DecodeResult::Failed(reason) => Err(SyncError::IncompleteClip(reason)),
        }
    }

    async fn seal_clip_upload(
        &self,
        clip: &ClipItem,
        id_bytes: &[u8; ID_SIZE],
        new_files: &mut Vec<String>,
    ) -> Result<(SealedRecord, BTreeMap<String, FileDescriptor>), SyncError> {
        let (files, item) = if let Some(deleted_at) = clip.deleted_at_ms {
            let wire = ClipWire { deleted_at: Some(deleted_at), clip: None };
            let item = serde_json::to_value(wire)
                .map_err(|err| SyncError::Serialization(err.to_string()))?;
            (BTreeMap::new(), item)
        } else {
            if clip.kind == ClipKind::Image && clip.image_bytes.is_none() {
                return Err(SyncError::IncompleteClip("image bytes missing locally".to_string()));
            }
            self.prepare_live_clip_envelope(clip, new_files).await?
        };
        let envelope = RecordEnvelope { v: PROTOCOL_VERSION, files: files.clone(), item };
        let json = serde_json::to_vec(&envelope)
            .map_err(|err| SyncError::Serialization(err.to_string()))?;
        let sealed = seal_record(&json, &self.keys.account_id, &self.keys.data_key, "clips", id_bytes)?;
        if sealed.ciphertext.len() as u64 > self.server_info.max_record_bytes {
            return Err(SyncError::RecordTooLarge);
        }
        Ok((sealed, files))
    }

    pub async fn delete_pending_clip_files(&self, db_path: &Path) -> Result<(), SyncError> {
        let scope = self.account_scope();
        let store = Storage::open(db_path)?;
        let mut deferred = None;
        for id in store.pending_clip_file_deletions(&scope)? {
            let result = match decode_fixed_b64::<ID_SIZE>(&id) {
                Ok(bytes) => self.client.delete_file(&self.keys, &hex::encode(bytes)).await,
                Err(err) => {
                    eprintln!("yank: invalid deleted clip file identifier: {err}");
                    Ok(())
                }
            };
            let result = result.map_err(SyncError::from).and_then(|()| {
                store.acknowledge_clip_file_deletion(&scope, &id).map_err(SyncError::from)
            });
            if let Err(err) = result {
                eprintln!("yank: could not finish deleting a clip attachment: {err}");
                deferred.get_or_insert(err);
            }
        }
        deferred.map_or(Ok(()), Err)
    }

    async fn prepare_live_clip_envelope(
        &self,
        clip: &ClipItem,
        newly_uploaded: &mut Vec<String>,
    ) -> Result<(BTreeMap<String, FileDescriptor>, serde_json::Value), SyncError> {
        let mut files = BTreeMap::new();
        let mut inline_text = clip.text_content.clone();
        let mut has_text_file = false;
        let mut has_image_file = false;
        let mut is_truncated = clip.is_truncated;
        let mut original_size_bytes = clip.original_size_bytes;

        // Preserve any incumbent rich-text file descriptor from Mac/iOS without modifying it.
        if clip.has_rich_file
            && let Some(rich_desc) = clip.remote_files.get("rich")
        {
            files.insert("rich".to_string(), rich_desc.clone());
        }
        let has_rich_file = files.contains_key("rich");
        let has_rich_content = clip.has_rich_content || has_rich_file;

        if clip.kind == ClipKind::Image {
            if let Some(image_bytes) = &clip.image_bytes {
                let desc = self
                    .reuse_or_upload_file("image", image_bytes, &clip.remote_files, newly_uploaded)
                    .await?;
                files.insert("image".to_string(), desc);
                has_image_file = true;
                original_size_bytes = Some(image_bytes.len() as i64);
            }
        } else if let Some(text) = &clip.text_content {
            let text_bytes = text.as_bytes();
            let needs_file = text_bytes.len() > INLINE_TEXT_LIMIT
                || (text_bytes.len() as u64) + 16_384 > self.server_info.max_record_bytes;
            if needs_file {
                if sealed_file_size(text_bytes.len() as u64)
                    .map(|s| s <= self.server_info.max_file_bytes)
                    .unwrap_or(false)
                {
                    let desc = self
                        .reuse_or_upload_file("text", text_bytes, &clip.remote_files, newly_uploaded)
                        .await?;
                    files.insert("text".to_string(), desc);
                    has_text_file = true;
                    is_truncated = false;
                    original_size_bytes = Some(text_bytes.len() as i64);
                    inline_text = Some(text.chars().take(PREVIEW_CHARS).collect());
                } else {
                    is_truncated = true;
                    original_size_bytes = Some(text_bytes.len() as i64);
                    inline_text = Some(text.chars().take(PREVIEW_CHARS).collect());
                }
            }
        }

        let origin = if clip.device_origin.is_empty() {
            self.device_name.clone()
        } else {
            clip.device_origin.clone()
        };
        let live = LiveClipWire {
            clip_type: if clip.kind == ClipKind::Image {
                "image".to_string()
            } else {
                "text".to_string()
            },
            timestamp: clip.timestamp_ms,
            source_app: clip.source_app.clone(),
            text_content: inline_text,
            has_text_file,
            has_image_file,
            has_rich_file,
            has_rich_content,
            is_pinned: clip.pinned,
            is_bookmarked: clip.bookmarked,
            tags: clip.tags.clone(),
            ocr_text: clip.ocr_text.clone(),
            is_truncated,
            original_size_bytes,
            search_index: clip.search_index.clone(),
            ai_tags: clip.ai_tags.clone(),
            ai_title: clip.ai_title.clone(),
            ai_enriched_at: clip.ai_enriched_at_ms,
            modified_at: clip.modified_at_ms,
            device_origin: origin.clone(),
            device_name: Some(origin).filter(|name| !name.is_empty() && name.len() <= DEVICE_NAME_MAX_BYTES),
            annotation_clocks: Some(ClipAnnotationClocks {
                pinned_at: clip.pinned_at_ms,
                bookmarked_at: clip.bookmarked_at_ms,
                tags_at: clip.tags_at_ms,
            }),
            source: clip.source_changed_at_ms.map(|changed_at| ClipSourceWire {
                address: clip.source_address.clone(),
                changed_at,
            }),
        };

        let mut item_val = serde_json::to_value(&ClipWire {
            deleted_at: None,
            clip: Some(live),
        })
        .map_err(|err| SyncError::Serialization(err.to_string()))?;

        if let Some(extras) = &clip.remote_extras {
            merge_json_extras(&mut item_val, extras);
        }
        attach_source_extras(&mut item_val, &clip.source_extras);

        Ok((files, item_val))
    }

    async fn reuse_or_upload_file(
        &self,
        slot: &str,
        plain: &[u8],
        incumbent_files: &BTreeMap<String, FileDescriptor>,
        newly_uploaded: &mut Vec<String>,
    ) -> Result<FileDescriptor, SyncError> {
        let digest_b64 = URL_SAFE_NO_PAD.encode(sha256(plain));
        if let Some(existing) = incumbent_files.get(slot)
            && existing.length == plain.len()
            && existing.sha256 == digest_b64
            && descriptor_file_id_hex(existing).is_ok()
        {
            return Ok(existing.clone());
        }
        if let Some(existing) = incumbent_files
            .values()
            .find(|d| d.length == plain.len() && d.sha256 == digest_b64)
            && descriptor_file_id_hex(existing).is_ok()
        {
            return Ok(existing.clone());
        }

        let Some(sealed_len) = sealed_file_size(plain.len() as u64) else {
            return Err(SyncError::FileTooLarge);
        };
        if sealed_len > self.server_info.max_file_bytes {
            return Err(SyncError::FileTooLarge);
        }
        let (stored, desc) = seal_file(plain)?;
        let file_id_hex = descriptor_file_id_hex(&desc)?;
        if let Err(err) = self
            .client
            .upload_file(
                &self.keys,
                &file_id_hex,
                SealedSource::Memory(&stored),
                sealed_len,
                self.server_info.resumable_upload,
            )
            .await
        {
            self.drop_pending_upload(&file_id_hex).await;
            return Err(err.into());
        }
        newly_uploaded.push(file_id_hex);
        Ok(desc)
    }

    /// Asks the server to forget an upload that was left half done and will not be carried on.
    async fn drop_pending_upload(&self, file_id_hex: &str) {
        if !self.server_info.resumable_upload {
            return;
        }
        if let Err(err) = self.client.delete_upload(&self.keys, file_id_hex).await {
            eprintln!("yank: could not drop an unfinished sync upload: {err}");
        }
    }

    async fn cleanup_uploaded_files(&self, file_ids: &[String]) {
        for file_id in file_ids {
            if let Err(err) = self.client.delete_file(&self.keys, file_id).await {
                eprintln!("yank: could not remove an unused sync file: {err}");
            }
        }
    }

    pub async fn upload_snippet(
        &self,
        initial_snippet: &SnippetItem,
        db_path: &Path,
    ) -> Result<u64, SyncError> {
        let id_bytes = decode_hex_id(&initial_snippet.id)?;
        let scope = self.account_scope();
        let mut working = initial_snippet.clone();
        let collection = working.kind.collection();
        let mut base_position = working.remote_position;

        for _ in 0..CONFLICT_RETRIES {
            let live = !working.deleted;
            let content_field = SnippetFieldWire {
                value: if live { working.content.clone() } else { String::new() },
                changed_at: working.content_changed_at_ms,
            };
            let (text, address) = match working.kind {
                SavedKind::Text => (Some(content_field), None),
                SavedKind::Link => (None, Some(content_field)),
            };
            let wire = SnippetWire {
                created_at: working.created_at_ms,
                name: SnippetFieldWire {
                    value: if live { working.title.clone() } else { String::new() },
                    changed_at: working.title_changed_at_ms,
                },
                keyword: Some(SnippetFieldWire {
                    value: working.keyword.clone().filter(|k| live && !k.is_empty()),
                    changed_at: working.keyword_changed_at_ms,
                }),
                group: Some(SnippetFieldWire {
                    value: working.group.clone().filter(|g| live && !g.is_empty()),
                    changed_at: working.group_changed_at_ms,
                }),
                text,
                address,
                deleted: SnippetFieldWire {
                    value: !live,
                    changed_at: working.deleted_changed_at_ms,
                },
            };

            let mut item_val = serde_json::to_value(&wire)
                .map_err(|err| SyncError::Serialization(err.to_string()))?;
            if !working.deleted
                && let Some(extras) = &working.remote_extras
            {
                merge_json_extras(&mut item_val, extras);
            }

            let envelope = RecordEnvelope {
                v: PROTOCOL_VERSION,
                files: BTreeMap::new(),
                item: item_val,
            };
            let json = serde_json::to_vec(&envelope)
                .map_err(|err| SyncError::Serialization(err.to_string()))?;
            let sealed = seal_record(
                &json,
                &self.keys.account_id,
                &self.keys.data_key,
                collection,
                &id_bytes,
            )?;
            if (sealed.ciphertext.len() as u64) > self.server_info.max_record_bytes {
                return Err(SyncError::RecordTooLarge);
            }

            match self
                .client
                .put_record(
                    &self.keys,
                    collection,
                    &working.id,
                    &sealed.write_salt,
                    sealed.ciphertext,
                    base_position,
                )
                .await
            {
                Ok(pos) => {
                    if let Ok(store) = Storage::open(db_path) {
                        let _ = store.mark_snippet_synced(
                            &working.id,
                            working.newest_change_ms(),
                            pos,
                            &scope,
                        );
                    }
                    return Ok(pos);
                }
                Err(SyncApiError::Status {
                    status: 412,
                    conflict_record,
                    ..
                }) => {
                    let Some(current) = conflict_record else {
                        base_position = None;
                        continue;
                    };
                    base_position = Some(current.position);
                    match self.decode_snippet_record(&current) {
                        DecodeResult::Ready(mut remote) => {
                            remote.account_scope = Some(scope.clone());
                            let mut merged = working.merge_with(&remote);
                            merged.remote_position = Some(current.position);
                            merged.account_scope = Some(scope.clone());
                            let differs = snippet_differs_from_remote(&merged, &remote);
                            merged.needs_sync = differs;
                            if let Ok(store) = Storage::open(db_path) {
                                let _ = store.upsert_snippet(&merged);
                            }
                            if !differs {
                                return Ok(current.position);
                            }
                            working = merged;
                        }
                        DecodeResult::Failed(reason) => {
                            return Err(SyncError::Serialization(reason));
                        }
                    }
                }
                Err(err) => return Err(SyncError::Api(err)),
            }
        }

        Err(SyncError::Serialization(
            "too many version conflicts while uploading snippet".to_string(),
        ))
    }

    pub async fn import_inbox(&self, db_path: &Path) -> Result<(usize, usize), SyncError> {
        let mut imported = 0usize;
        let mut needs_device = 0usize;
        let mut after: Option<String> = None;

        loop {
            let page = self.client.list_inbox(&self.keys, after.as_deref()).await?;
            for item in &page.items {
                let id_bytes = match decode_hex_id(&item.id) {
                    Ok(id) => id,
                    Err(err) => {
                        self.discard_inbox_item(&item.id, &format!("could not be opened: {err}")).await;
                        continue;
                    }
                };
                let enc_bytes = match URL_SAFE_NO_PAD.decode(&item.enc) {
                    Ok(enc) => enc,
                    Err(err) => {
                        self.discard_inbox_item(&item.id, &format!("could not be opened: {err}")).await;
                        continue;
                    }
                };
                let ct_bytes = match URL_SAFE_NO_PAD.decode(&item.ciphertext) {
                    Ok(bytes) => bytes,
                    Err(err) => {
                        self.discard_inbox_item(&item.id, &format!("could not be opened: {err}")).await;
                        continue;
                    }
                };
                let opened = match open_inbox_item(
                    &self.keys.inbox_key,
                    &self.keys.xwing_seed,
                    &self.keys.account_id,
                    &id_bytes,
                    &enc_bytes,
                    &ct_bytes,
                ) {
                    Ok(opened) => opened,
                    Err(CryptoError::InboxNeedsAnotherDevice) => {
                        let first = self
                            .reported_unopenable_inbox
                            .lock()
                            .map(|mut seen| seen.insert(item.id.clone()))
                            .unwrap_or(false);
                        if first {
                            eprintln!(
                                "yank: another device can import inbox item {}",
                                item.id
                            );
                            needs_device += 1;
                        }
                        continue;
                    }
                    Err(err) => {
                        self.discard_inbox_item(&item.id, &format!("could not be opened: {err}")).await;
                        continue;
                    }
                };

                if opened.save.is_some() && inbox_attribution(&opened, &item.kind, &item.source).0 != WEBHOOK_TOKEN_KIND {
                    self.discard_inbox_item(&item.id, "asks to be saved but did not come from a webhook").await;
                    continue;
                }
                if let Some(save) = opened.save
                    && let Some(result) = self.import_saved_item(&id_bytes, &opened, save, db_path).await?
                {
                    match result {
                        InboxClipPutResult::Created => {
                            imported += 1;
                            let _ = self.client.delete_inbox_item(&self.keys, &item.id).await;
                        }
                        InboxClipPutResult::AlreadyExists => {
                            let _ = self.client.delete_inbox_item(&self.keys, &item.id).await;
                        }
                        InboxClipPutResult::Skipped => eprintln!(
                            "yank: inbox item {} could not be imported and was left queued",
                            item.id
                        ),
                        InboxClipPutResult::Refused => {
                            self.discard_inbox_item(&item.id, "was refused by the server or is too large").await;
                        }
                    }
                    continue;
                }

                let planned = build_inbox_clips(&id_bytes, &opened, &item.kind, &item.source).unwrap_or_default();
                if planned.is_empty() {
                    self.discard_inbox_item(&item.id, "holds nothing that can be imported").await;
                    continue;
                }

                let mut any_created = false;
                let mut all_settled = true;

                for planned_clip in planned {
                    match self.publish_inbox_clip(&planned_clip).await {
                        Ok(InboxClipPutResult::Created) => {
                            any_created = true;
                        }
                        Ok(InboxClipPutResult::AlreadyExists) => {}
                        Ok(InboxClipPutResult::Refused) => {
                            eprintln!("yank: a part of inbox item {} was refused by the server or is too large, so it was dropped", item.id);
                        }
                        Ok(InboxClipPutResult::Skipped) => {
                            all_settled = false;
                            break;
                        }
                        Err(err) => return Err(err),
                    }
                }

                if all_settled {
                    if any_created {
                        imported += 1;
                    }
                    let _ = self.client.delete_inbox_item(&self.keys, &item.id).await;
                }
            }
            if !page.more || page.next.is_empty() {
                break;
            }
            if after.as_deref() == Some(page.next.as_str()) {
                break;
            }
            after = Some(page.next);
        }
        Ok((imported, needs_device))
    }

    /// Deletes an inbox item this client can never import, so that it does not wait on the server for ever.
    async fn discard_inbox_item(&self, id_hex: &str, reason: &str) {
        eprintln!("yank: inbox item {id_hex} {reason}, so it was deleted");
        if let Err(err) = self.client.delete_inbox_item(&self.keys, id_hex).await {
            eprintln!("yank: could not delete inbox item {id_hex}: {err}");
        }
    }

    /// Makes the page or the note an inbox item asks for. `None` when the item does not fit that request, so
    /// that it is imported as a clip instead. A page or a note that Saved holds already is not made again.
    async fn import_saved_item(
        &self,
        item_id: &[u8; ID_SIZE],
        opened: &InboxPlaintext,
        save: InboxSave,
        db_path: &Path,
    ) -> Result<Option<InboxClipPutResult>, SyncError> {
        let id_hex = hex::encode(item_id);
        let device = hex::encode(self.device_id);
        let created_at = opened.received_at.saturating_mul(1000);
        let live = Storage::open(db_path)?.live_saved()?;
        let mut files = BTreeMap::new();
        let mut uploaded: Vec<String> = Vec::new();
        let record = match save {
            InboxSave::Page => {
                let address = opened.text.trim();
                if !is_web_address(address) {
                    return Ok(None);
                }
                if live
                    .iter()
                    .any(|record| record.kind == KIND_PAGE && record.address().as_deref() == Some(address))
                {
                    return Ok(Some(InboxClipPutResult::AlreadyExists));
                }
                let title = opened.title.as_deref().unwrap_or_default();
                let title: String = title.chars().take(MAX_PAGE_TITLE_CHARS).collect();
                let page_text = opened
                    .attachments
                    .iter()
                    .find(|attachment| attachment.name == PAGE_TEXT_ATTACHMENT_NAME && attachment.data.len() as u64 <= MAX_PAGE_TEXT_BYTES);
                if let Some(attachment) = page_text {
                    match self.upload_inbox_blob(&attachment.data).await {
                        Ok((file_id_hex, descriptor)) => {
                            uploaded.push(file_id_hex);
                            files.insert(FILE_TEXT.to_string(), descriptor);
                        }
                        Err(err) if is_fatal_inbox_error(&err) => return Err(err),
                        Err(err) => return Ok(Some(upload_outcome(&err))),
                    }
                }
                SavedRecord::page(
                    id_hex,
                    address,
                    &title,
                    !files.is_empty(),
                    created_at,
                    Some(&device),
                    Some(&self.device_name),
                )
            }
            InboxSave::Note => {
                let cut = &opened.text[..floor_char_boundary(&opened.text, MAX_NOTE_BYTES)];
                let text = cut.trim();
                if text.is_empty() {
                    return Ok(None);
                }
                if live.iter().any(|record| record.kind == KIND_NOTE && record.text().trim() == text) {
                    return Ok(Some(InboxClipPutResult::AlreadyExists));
                }
                SavedRecord::note(id_hex, cut, None, created_at, Some(&device), Some(&self.device_name))
            }
        };
        let result = self.put_new_saved(&record, &files).await;
        if !matches!(result, Ok(InboxClipPutResult::Created)) {
            self.cleanup_uploaded_files(&uploaded).await;
        }
        result.map(Some)
    }

    /// Writes a Saved record that is new to the server.
    async fn put_new_saved(
        &self,
        record: &SavedRecord,
        files: &BTreeMap<String, FileDescriptor>,
    ) -> Result<InboxClipPutResult, SyncError> {
        let id_bytes = decode_hex_id(&record.id)?;
        let envelope = RecordEnvelope {
            v: PROTOCOL_VERSION,
            files: files.clone(),
            item: record.to_item(),
        };
        let json = serde_json::to_vec(&envelope).map_err(|err| SyncError::Serialization(err.to_string()))?;
        let sealed = seal_record(&json, &self.keys.account_id, &self.keys.data_key, SAVED_COLLECTION, &id_bytes)?;
        if (sealed.ciphertext.len() as u64) > self.server_info.max_record_bytes {
            return Ok(InboxClipPutResult::Refused);
        }
        match self
            .client
            .put_record(&self.keys, SAVED_COLLECTION, &record.id, &sealed.write_salt, sealed.ciphertext, None)
            .await
        {
            Ok(_) => Ok(InboxClipPutResult::Created),
            Err(SyncApiError::Status { status: 409 | 412, .. }) => Ok(InboxClipPutResult::AlreadyExists),
            Err(err) if err.is_fatal_sync() => Err(SyncError::Api(err)),
            Err(_) => Ok(InboxClipPutResult::Refused),
        }
    }

    async fn publish_inbox_clip(
        &self,
        clip: &PlannedInboxClip,
    ) -> Result<InboxClipPutResult, SyncError> {
        let mut files = BTreeMap::new();
        let mut uploaded: Vec<String> = Vec::new();
        let mut live = clip.live.clone();

        if let Some(img_bytes) = &clip.image_file {
            match self.upload_inbox_blob(img_bytes).await {
                Ok((file_id_hex, desc)) => {
                    uploaded.push(file_id_hex);
                    files.insert("image".to_string(), desc);
                    live.has_image_file = true;
                }
                Err(err) => {
                    self.cleanup_uploaded_files(&uploaded).await;
                    if is_fatal_inbox_error(&err) {
                        return Err(err);
                    }
                    return Ok(upload_outcome(&err));
                }
            }
        }

        if let Some(text_bytes) = &clip.text_file {
            match self.upload_inbox_blob(text_bytes).await {
                Ok((file_id_hex, desc)) => {
                    uploaded.push(file_id_hex);
                    files.insert("text".to_string(), desc);
                    live.has_text_file = true;
                }
                Err(err) => {
                    self.cleanup_uploaded_files(&uploaded).await;
                    if is_fatal_inbox_error(&err) {
                        return Err(err);
                    }
                    return Ok(upload_outcome(&err));
                }
            }
        }

        let sealed = match self.seal_inbox_clip(&clip.id, &live, &files) {
            Ok(s) => s,
            Err(_) => {
                self.cleanup_uploaded_files(&uploaded).await;
                return Ok(InboxClipPutResult::Skipped);
            }
        };

        // If an inline text record still exceeds the server's max_record_bytes, fall back to file-backed upload.
        let sealed = if (sealed.ciphertext.len() as u64) > self.server_info.max_record_bytes {
            if !live.has_text_file
                && let Some(full_text) = live.text_content.clone()
                && !full_text.is_empty()
            {
                let full_bytes = full_text.as_bytes();
                match self.upload_inbox_blob(full_bytes).await {
                    Ok((file_id_hex, desc)) => {
                        uploaded.push(file_id_hex);
                        files.insert("text".to_string(), desc);
                        live.has_text_file = true;
                        live.original_size_bytes = Some(full_bytes.len() as i64);
                        live.text_content = Some(full_text.chars().take(PREVIEW_CHARS).collect());
                        match self.seal_inbox_clip(&clip.id, &live, &files) {
                            Ok(re_sealed)
                                if (re_sealed.ciphertext.len() as u64)
                                    <= self.server_info.max_record_bytes =>
                            {
                                re_sealed
                            }
                            Ok(_) => {
                                self.cleanup_uploaded_files(&uploaded).await;
                                return Ok(InboxClipPutResult::Refused);
                            }
                            Err(_) => {
                                self.cleanup_uploaded_files(&uploaded).await;
                                return Ok(InboxClipPutResult::Skipped);
                            }
                        }
                    }
                    Err(err) => {
                        self.cleanup_uploaded_files(&uploaded).await;
                        if is_fatal_inbox_error(&err) {
                            return Err(err);
                        }
                        return Ok(upload_outcome(&err));
                    }
                }
            } else {
                self.cleanup_uploaded_files(&uploaded).await;
                return Ok(InboxClipPutResult::Refused);
            }
        } else {
            sealed
        };

        let id_hex = hex::encode(clip.id);
        match self
            .client
            .put_record(
                &self.keys,
                "clips",
                &id_hex,
                &sealed.write_salt,
                sealed.ciphertext,
                None,
            )
            .await
        {
            Ok(_) => Ok(InboxClipPutResult::Created),
            Err(SyncApiError::Status {
                status: 409 | 412, ..
            }) => {
                self.cleanup_uploaded_files(&uploaded).await;
                Ok(InboxClipPutResult::AlreadyExists)
            }
            Err(err) => {
                let fatal = err.is_fatal_sync();
                if err.is_record_write_refused() || !fatal {
                    self.cleanup_uploaded_files(&uploaded).await;
                }
                if fatal {
                    Err(SyncError::Api(err))
                } else {
                    Ok(InboxClipPutResult::Refused)
                }
            }
        }
    }

    fn seal_inbox_clip(
        &self,
        id: &[u8; ID_SIZE],
        live: &LiveClipWire,
        files: &BTreeMap<String, FileDescriptor>,
    ) -> Result<crypto::SealedRecord, SyncError> {
        let envelope = RecordEnvelope {
            v: PROTOCOL_VERSION,
            files: files.clone(),
            item: serde_json::to_value(&ClipWire {
                deleted_at: None,
                clip: Some(live.clone()),
            })
            .map_err(|err| SyncError::Serialization(err.to_string()))?,
        };
        let json = serde_json::to_vec(&envelope)
            .map_err(|err| SyncError::Serialization(err.to_string()))?;
        Ok(seal_record(
            &json,
            &self.keys.account_id,
            &self.keys.data_key,
            "clips",
            id,
        )?)
    }

    async fn upload_inbox_blob(
        &self,
        plain: &[u8],
    ) -> Result<(String, FileDescriptor), SyncError> {
        let Some(sealed_len) = sealed_file_size(plain.len() as u64) else {
            return Err(SyncError::FileTooLarge);
        };
        if sealed_len > self.server_info.max_file_bytes {
            return Err(SyncError::FileTooLarge);
        }
        let (stored, desc) = seal_file(plain)?;
        let file_id_hex = descriptor_file_id_hex(&desc)?;
        if let Err(err) = self
            .client
            .upload_file(
                &self.keys,
                &file_id_hex,
                SealedSource::Memory(&stored),
                sealed_len,
                self.server_info.resumable_upload,
            )
            .await
        {
            self.drop_pending_upload(&file_id_hex).await;
            return Err(err.into());
        }
        Ok((file_id_hex, desc))
    }

    pub async fn pull_changes(
        &self,
        after: u64,
        wait_seconds: u64,
        db_path: &Path,
    ) -> Result<SyncPullOutcome, SyncError> {
        let files_dir = Storage::saved_files_dir_for(db_path);
        let files_dir = files_dir.as_path();
        let capped_wait = wait_seconds.min(self.server_info.max_wait_seconds);
        let mut page = self
            .client
            .get_changes(&self.keys, after, capped_wait)
            .await?;
        let mut inbox_arrivals = 0usize;
        let mut inbox_needs_device = 0usize;
        if page.inbox > 0 {
            match self.import_inbox(db_path).await {
                Ok((imported, needs_device)) => {
                    inbox_arrivals = imported;
                    inbox_needs_device = needs_device;
                    if imported > 0 {
                        page = self.client.get_changes(&self.keys, after, 0).await?;
                    }
                }
                Err(err) if is_fatal_inbox_error(&err) => return Err(err),
                Err(err) => {
                    eprintln!("yank: inbox import deferred: {err}");
                }
            }
        }

        let mut clips = Vec::new();
        let mut snippets = Vec::new();
        let mut devices = Vec::new();
        let mut notices = Vec::new();
        let mut saved = Vec::new();
        let mut failed_retries = Vec::new();
        let mut retention: Option<RemoteRetention> = None;

        for rec in &page.records {
            match rec.collection.as_str() {
                SETTINGS_COLLECTION => match self.decode_settings_record(rec) {
                    DecodeResult::Ready(remote) => retention = Some(remote),
                    DecodeResult::Failed(reason) => {
                        eprintln!("yank: settings record skipped: {reason}");
                    }
                },
                "clips" => match self.decode_clip_record(rec).await {
                    DecodeResult::Ready(clip) => clips.push(clip),
                    DecodeResult::Failed(reason) => {
                        failed_retries.push(SyncRetryRecord {
                            collection: rec.collection.clone(),
                            id: rec.id.clone(),
                            position: rec.position,
                            reason,
                        });
                    }
                },
                "snippets" | "quicklinks" => match self.decode_snippet_record(rec) {
                    DecodeResult::Ready(snippet) => snippets.push(snippet),
                    DecodeResult::Failed(reason) => {
                        failed_retries.push(SyncRetryRecord {
                            collection: rec.collection.clone(),
                            id: rec.id.clone(),
                            position: rec.position,
                            reason,
                        });
                    }
                },
                "devices" => match self.decode_device_record(rec) {
                    DecodeResult::Ready(dev) => devices.push(dev),
                    DecodeResult::Failed(reason) => {
                        failed_retries.push(SyncRetryRecord {
                            collection: rec.collection.clone(),
                            id: rec.id.clone(),
                            position: rec.position,
                            reason,
                        });
                    }
                },
                SAVED_COLLECTION => match self.decode_saved_record(rec, files_dir).await {
                    DecodeResult::Ready(record) => saved.push(record),
                    DecodeResult::Failed(reason) => {
                        failed_retries.push(SyncRetryRecord {
                            collection: rec.collection.clone(),
                            id: rec.id.clone(),
                            position: rec.position,
                            reason,
                        });
                    }
                },
                NOTICES_COLLECTION => match self.decode_notice_record(rec) {
                    Ok(entry) => notices.push((entry, rec.position)),
                    // A notice is short-lived and never changes, so one that cannot be read is skipped.
                    Err(reason) => eprintln!("yank: notice {} skipped: {reason}", rec.id),
                },
                _ => {}
            }
        }

        Ok(SyncPullOutcome {
            clips,
            retention,
            snippets,
            devices,
            notices,
            saved,
            failed_retries,
            inbox_arrivals,
            inbox_needs_device,
            next_bookmark: page.next,
            more: page.more,
        })
    }

    pub async fn retry_failed_records(
        &self,
        retries: &[SyncRetryRecord],
        db_path: &Path,
    ) -> Result<
        (
            Vec<ClipItem>,
            Vec<SnippetItem>,
            Vec<SyncedDevice>,
            Vec<PulledSaved>,
            Vec<(String, String)>,
            Vec<SyncRetryRecord>,
        ),
        SyncError,
    > {
        let files_dir = Storage::saved_files_dir_for(db_path);
        let files_dir = files_dir.as_path();
        let mut clips = Vec::new();
        let mut snippets = Vec::new();
        let mut devices = Vec::new();
        let mut saved = Vec::new();
        let mut resolved = Vec::new();
        let mut still_failed = Vec::new();

        for retry in retries {
            let rec = match self
                .client
                .get_record(&self.keys, &retry.collection, &retry.id)
                .await
            {
                Ok(r) => r,
                Err(SyncApiError::Status { status: 404, .. }) => {
                    resolved.push((retry.collection.clone(), retry.id.clone()));
                    continue;
                }
                Err(err) if err.is_fatal_sync() => return Err(SyncError::Api(err)),
                Err(err) => {
                    still_failed.push(SyncRetryRecord {
                        collection: retry.collection.clone(),
                        id: retry.id.clone(),
                        position: retry.position,
                        reason: err.to_string(),
                    });
                    continue;
                }
            };

            match retry.collection.as_str() {
                "clips" => match self.decode_clip_record(&rec).await {
                    DecodeResult::Ready(clip) => {
                        clips.push(clip);
                        resolved.push((retry.collection.clone(), retry.id.clone()));
                    }
                    DecodeResult::Failed(reason) => {
                        still_failed.push(SyncRetryRecord {
                            collection: retry.collection.clone(),
                            id: retry.id.clone(),
                            position: rec.position,
                            reason,
                        });
                    }
                },
                "snippets" | "quicklinks" => match self.decode_snippet_record(&rec) {
                    DecodeResult::Ready(snippet) => {
                        snippets.push(snippet);
                        resolved.push((retry.collection.clone(), retry.id.clone()));
                    }
                    DecodeResult::Failed(reason) => {
                        still_failed.push(SyncRetryRecord {
                            collection: retry.collection.clone(),
                            id: retry.id.clone(),
                            position: rec.position,
                            reason,
                        });
                    }
                },
                SAVED_COLLECTION => match self.decode_saved_record(&rec, files_dir).await {
                    DecodeResult::Ready(record) => {
                        saved.push(record);
                        resolved.push((retry.collection.clone(), retry.id.clone()));
                    }
                    DecodeResult::Failed(reason) => {
                        still_failed.push(SyncRetryRecord {
                            collection: retry.collection.clone(),
                            id: retry.id.clone(),
                            position: rec.position,
                            reason,
                        });
                    }
                },
                "devices" => match self.decode_device_record(&rec) {
                    DecodeResult::Ready(dev) => {
                        devices.push(dev);
                        resolved.push((retry.collection.clone(), retry.id.clone()));
                    }
                    DecodeResult::Failed(reason) => {
                        still_failed.push(SyncRetryRecord {
                            collection: retry.collection.clone(),
                            id: retry.id.clone(),
                            position: rec.position,
                            reason,
                        });
                    }
                },
                _ => {
                    resolved.push((retry.collection.clone(), retry.id.clone()));
                }
            }
        }

        Ok((clips, snippets, devices, saved, resolved, still_failed))
    }

    pub async fn create_share_link(
        &self,
        clip: &ClipItem,
        web_client_origin: &str,
    ) -> Result<String, SyncError> {
        let trimmed_client = web_client_origin.trim();
        if trimmed_client.is_empty() {
            return Err(SyncError::Serialization(
                "Set a web client address in Sync settings before sharing links.".to_string(),
            ));
        }
        let normalized_client = crypto::normalize_server_address(trimmed_client)?;
        let client_origin = strip_default_port(&normalized_client);
        let server_origin = strip_default_port(self.client.base_url());
        if api_host_covered_by_client(&client_origin, &server_origin) {
            return Err(SyncError::Serialization(
                SEPARATE_WEB_CLIENT_HOST_ERROR.to_string(),
            ));
        }
        let payload = if clip.kind == ClipKind::Image {
            let bytes = clip.image_bytes.as_ref().ok_or_else(|| {
                SyncError::Serialization("clip image bytes unavailable".to_string())
            })?;
            SharePayload {
                v: PROTOCOL_VERSION,
                kind: "image".to_string(),
                text: None,
                name: Some("clip.png".to_string()),
                mime: Some("image/png".to_string()),
                data: Some(URL_SAFE_NO_PAD.encode(bytes)),
            }
        } else {
            SharePayload {
                v: PROTOCOL_VERSION,
                kind: "text".to_string(),
                text: Some(clip.text_content.clone().unwrap_or_default()),
                name: None,
                mime: None,
                data: None,
            }
        };
        let sealed = seal_share(&payload)?;
        let expires_at = now_unix_seconds() as i64 + SHARE_LINK_DAYS * SECONDS_PER_DAY;
        self.client
            .create_share(
                &self.keys,
                &sealed.id_hex,
                &sealed.ciphertext,
                expires_at,
                true,
            )
            .await?;
        let server_origin = strip_default_port(self.client.base_url());
        let encoded_server = percent_encode_component(&server_origin);
        Ok(format!(
            "{client_origin}/#/s/{encoded_server}/{}/{}",
            sealed.id_hex, sealed.key_fragment
        ))
    }

    async fn decode_clip_record(&self, rec: &RemoteRecord) -> DecodeResult<ClipItem> {
        self.decode_clip_record_with_content(rec, true).await
    }

    async fn decode_clip_record_with_content(
        &self,
        rec: &RemoteRecord,
        include_content: bool,
    ) -> DecodeResult<ClipItem> {
        let id_bytes = match decode_hex_id(&rec.id) {
            Ok(id) => id,
            Err(err) => return DecodeResult::Failed(format!("invalid clip id: {err}")),
        };
        let salt = match decode_fixed_b64::<KEY_SIZE>(&rec.salt) {
            Ok(s) => s,
            Err(err) => return DecodeResult::Failed(format!("invalid record salt: {err}")),
        };
        let ct = match URL_SAFE_NO_PAD.decode(&rec.ciphertext) {
            Ok(bytes) => bytes,
            Err(err) => return DecodeResult::Failed(format!("invalid ciphertext encoding: {err}")),
        };
        let plain = match open_record_for_account(
            &salt,
            &ct,
            &self.keys,
            &rec.collection,
            &id_bytes,
        ) {
            Ok(p) => p,
            Err(err) => return DecodeResult::Failed(format!("record decrypt failed: {err}")),
        };
        let envelope = match serde_json::from_slice::<RecordEnvelope>(&plain) {
            Ok(env) => env,
            Err(err) => return DecodeResult::Failed(format!("invalid envelope JSON: {err}")),
        };
        if envelope.v != PROTOCOL_VERSION {
            return DecodeResult::Failed(format!("unsupported record version {}", envelope.v));
        }
        let extras = extract_clip_extras(&envelope.item);
        let source_extras = extract_source_extras(&envelope.item);
        let wire = match serde_json::from_value::<ClipWire>(envelope.item) {
            Ok(w) => w,
            Err(_) => return DecodeResult::Failed("invalid clip JSON".to_string()),
        };
        if let Some(deleted_at) = wire.deleted_at {
            if wire.clip.is_some() {
                return DecodeResult::Failed("clip record has both deletedAt and clip".to_string());
            }
            return DecodeResult::Ready(ClipItem::tombstone(
                rec.id.clone(),
                deleted_at,
                Some(rec.position),
            ));
        }
        let Some(live) = wire.clip else {
            return DecodeResult::Failed("clip record missing live payload".to_string());
        };

        let mut text_content = live.text_content.clone();
        if include_content && live.has_text_file {
            let Some(desc) = envelope.files.get("text") else {
                return DecodeResult::Failed("missing text file descriptor".to_string());
            };
            let bytes = match self.download_and_open_file(desc).await {
                Ok(b) => b,
                Err(err) => {
                    return DecodeResult::Failed(format!("text file download failed: {err}"));
                }
            };
            let full_text = match String::from_utf8(bytes) {
                Ok(t) => t,
                Err(err) => {
                    return DecodeResult::Failed(format!("text file invalid UTF-8: {err}"));
                }
            };
            text_content = Some(full_text);
        }

        let mut image_bytes = None;
        if include_content && live.has_image_file {
            let Some(desc) = envelope.files.get("image") else {
                return DecodeResult::Failed("missing image file descriptor".to_string());
            };
            match self.download_and_open_file(desc).await {
                Ok(bytes) => image_bytes = Some(bytes),
                Err(err) => {
                    return DecodeResult::Failed(format!("image file download failed: {err}"));
                }
            }
        }

        let clocks = live.annotation_clocks.as_ref();
        let pinned_at_ms = clocks.map(|c| c.pinned_at).unwrap_or(live.modified_at);
        let bookmarked_at_ms = clocks.map(|c| c.bookmarked_at).unwrap_or(live.modified_at);
        let tags_at_ms = clocks.map(|c| c.tags_at).unwrap_or(live.modified_at);

        let kind = if live.clip_type == "image" {
            ClipKind::Image
        } else {
            ClipKind::classify_text(text_content.as_deref().unwrap_or(""))
        };

        let (source_address, source_changed_at_ms) = match live.source {
            Some(src) => (src.address, Some(src.changed_at)),
            None => (None, None),
        };

        let item = ClipItem {
            id: rec.id.clone(),
            kind,
            text_content,
            image_bytes,
            image_thumb: None,
            source_app: live.source_app,
            source_address,
            source_changed_at_ms,
            source_extras,
            timestamp_ms: live.timestamp,
            modified_at_ms: live.modified_at,
            pinned: live.is_pinned,
            pinned_at_ms,
            bookmarked: live.is_bookmarked,
            bookmarked_at_ms,
            tags: live.tags,
            tags_at_ms,
            ocr_text: live.ocr_text,
            search_index: live.search_index,
            ai_tags: live.ai_tags,
            ai_title: live.ai_title,
            ai_enriched_at_ms: live.ai_enriched_at,
            is_truncated: live.is_truncated,
            original_size_bytes: live.original_size_bytes,
            has_rich_content: live.has_rich_content,
            has_rich_file: live.has_rich_file,
            device_origin: live
                .device_name
                .filter(|name| !name.is_empty())
                .unwrap_or(live.device_origin),
            remote_files: envelope.files,
            remote_extras: extras,
            remote_position: Some(rec.position),
            deleted_at_ms: None,
            needs_sync: false,
            account_scope: Some(self.account_scope()),
        };
        DecodeResult::Ready(item)
    }

    /// Opens a record and returns its envelope. For the collections whose items are plain JSON.
    fn open_envelope(&self, rec: &RemoteRecord) -> Result<RecordEnvelope, String> {
        self.open_envelope_with(rec, false)
    }

    fn open_envelope_with(&self, rec: &RemoteRecord, current_key_only: bool) -> Result<RecordEnvelope, String> {
        let id_bytes = decode_hex_id(&rec.id).map_err(|err| format!("invalid record id: {err}"))?;
        let salt = decode_fixed_b64::<KEY_SIZE>(&rec.salt).map_err(|err| format!("invalid record salt: {err}"))?;
        let ciphertext = URL_SAFE_NO_PAD
            .decode(rec.ciphertext.trim_end_matches('='))
            .map_err(|err| format!("invalid ciphertext encoding: {err}"))?;
        let opened = if current_key_only {
            open_record(&salt, &ciphertext, &self.keys.account_id, &self.keys.data_key, &rec.collection, &id_bytes)
        } else {
            open_record_for_account(&salt, &ciphertext, &self.keys, &rec.collection, &id_bytes)
        };
        let plain = opened.map_err(|err| format!("decrypt failed: {err}"))?;
        let envelope = serde_json::from_slice::<RecordEnvelope>(&plain)
            .map_err(|err| format!("invalid envelope JSON: {err}"))?;
        if envelope.v != PROTOCOL_VERSION {
            return Err("unknown record version".to_string());
        }
        Ok(envelope)
    }

    /// A Saved record from the server, with the files it names fetched into `files_dir`.
    async fn decode_saved_record(&self, rec: &RemoteRecord, files_dir: &Path) -> DecodeResult<PulledSaved> {
        let envelope = match self.open_envelope(rec) {
            Ok(envelope) => envelope,
            Err(reason) => return DecodeResult::Failed(reason),
        };
        let record = match SavedRecord::from_item(&rec.id, &envelope.item) {
            Ok(record) => record,
            Err(reason) => return DecodeResult::Failed(reason),
        };
        let named = record.file_names();
        // A known kind names only the files it carries, and a deleted record names none.
        if record.is_known_kind() && envelope.files.keys().any(|name| !named.contains(&name.as_str())) {
            return DecodeResult::Failed("invalid file descriptor".to_string());
        }
        for (name, descriptor) in &envelope.files {
            let limit = match name.as_str() {
                FILE_TEXT => MAX_PAGE_TEXT_BYTES,
                FILE_TRANSCRIPT => MAX_TRANSCRIPT_BYTES,
                FILE_CONTENT => self.server_info.max_file_bytes,
                // A file name this build does not know belongs to a kind it cannot show, so there is nothing to fetch.
                _ => continue,
            };
            if descriptor.length as u64 > limit {
                return DecodeResult::Failed("invalid file descriptor".to_string());
            }
            if let Err(err) = self.fetch_saved_file(descriptor, files_dir).await {
                return DecodeResult::Failed(format!("could not fetch a file: {err}"));
            }
        }
        DecodeResult::Ready(PulledSaved {
            record,
            files: envelope.files,
            position: rec.position,
        })
    }

    /// Fetches one file of a Saved record into `files_dir`, unless it is there already. A download that broke
    /// off carries on from its last whole chunk.
    async fn fetch_saved_file(&self, descriptor: &FileDescriptor, files_dir: &Path) -> Result<(), SyncError> {
        let sha256 = hex::encode(URL_SAFE_NO_PAD.decode(&descriptor.sha256).map_err(|_| CryptoError::InvalidLength)?);
        let target = files_dir.join(&sha256);
        if std::fs::metadata(&target).is_ok_and(|meta| meta.len() == descriptor.length as u64) {
            return Ok(());
        }
        crate::config::ensure_private_dir(files_dir).map_err(file_io)?;
        let partial = target.with_extension(PARTIAL_EXTENSION);
        let mut opener = FileOpener::new(descriptor)?;
        let (std_file, mut opener) = {
            let path = partial.clone();
            let chunks = descriptor.chunks;
            tokio::task::spawn_blocking(move || {
                let file = open_partial(&path, &mut opener, chunks)?;
                Ok::<_, SyncError>((file, opener))
            })
            .await
            .map_err(|err| SyncError::FileIo(err.to_string()))??
        };
        let mut file = tokio::fs::File::from_std(std_file);
        let offset = opener.sealed_offset();
        let response = self
            .client
            .get_file_from(&self.keys, &descriptor_file_id_hex(descriptor)?, offset)
            .await?;
        if offset > 0 && response.status().as_u16() != PARTIAL_CONTENT_STATUS {
            // The server sent the whole file, so start over.
            opener = FileOpener::new(descriptor)?;
            file.set_len(0).await.map_err(file_io)?;
            file.seek(std::io::SeekFrom::Start(0)).await.map_err(file_io)?;
        }
        let mut body = response.bytes_stream();
        while let Some(piece) = body.next().await {
            let sealed = piece.map_err(SyncApiError::from)?;
            match opener.push(&sealed) {
                Ok(plain) => file.write_all(&plain).await.map_err(file_io)?,
                Err(err) => {
                    discard(&partial).await;
                    return Err(err.into());
                }
            }
        }
        if let Err(err) = opener.finish() {
            discard(&partial).await;
            return Err(err.into());
        }
        file.sync_all().await.map_err(file_io)?;
        drop(file);
        tokio::fs::rename(&partial, &target).await.map_err(file_io)
    }

    /// Sends the file at `source`. A server that takes resumable uploads gets it sealed a few chunks at a time as
    /// they go, and when the send breaks off the id and key stay in a note, so that the next try, even after a
    /// restart, seals again from the chunk the server stopped at. An older server gets it whole, sealed into a
    /// private file beside the source so that a large file is never held whole in memory.
    async fn upload_saved_file(&self, source: &Path, length: u64) -> Result<FileDescriptor, SyncError> {
        let Some(sealed_len) = sealed_file_size(length) else {
            return Err(SyncError::FileTooLarge);
        };
        if sealed_len > self.server_info.max_file_bytes {
            return Err(SyncError::FileTooLarge);
        }
        if !self.server_info.resumable_upload {
            let sealed_path = source.with_extension(SEALED_EXTENSION);
            let from = source.to_path_buf();
            let to = sealed_path.clone();
            let descriptor = tokio::task::spawn_blocking(move || seal_to_file(&from, &to, length))
                .await
                .map_err(|err| SyncError::FileIo(err.to_string()))??;
            let sent = self
                .client
                .upload_file(
                    &self.keys,
                    &descriptor_file_id_hex(&descriptor)?,
                    SealedSource::Disk(&sealed_path),
                    sealed_len,
                    false,
                )
                .await;
            discard(&sealed_path).await;
            sent?;
            return Ok(descriptor);
        }
        let pending_path = source.with_extension(PENDING_EXTENSION);
        let descriptor = match pending_upload(source, &pending_path, length).await {
            Some(descriptor) => descriptor,
            None => {
                let from = source.to_path_buf();
                let described = tokio::task::spawn_blocking(move || describe_source(&from, length))
                    .await
                    .map_err(|err| SyncError::FileIo(err.to_string()))??;
                write_pending(&pending_path, &described).await?;
                described
            }
        };
        let file_id_hex = descriptor_file_id_hex(&descriptor)?;
        let sent = self
            .client
            .upload_file(
                &self.keys,
                &file_id_hex,
                SealedSource::Resealed {
                    source,
                    descriptor: &descriptor,
                },
                sealed_len,
                true,
            )
            .await;
        match &sent {
            Ok(()) => discard(&pending_path).await,
            Err(err) if !may_resume(err) => {
                self.drop_pending_upload(&file_id_hex).await;
                discard(&pending_path).await;
            }
            Err(_) => {}
        }
        sent?;
        Ok(descriptor)
    }

    /// Writes a Saved record, and the files it carries that the server does not hold yet. `Ok(None)` when a file
    /// the record needs is not on this computer, so the record waits.
    pub async fn upload_saved(&self, dirty: &StoredSaved, db_path: &Path) -> Result<Option<u64>, SyncError> {
        let id_bytes = decode_hex_id(&dirty.record.id)?;
        let scope = self.account_scope();
        let files_dir = Storage::saved_files_dir_for(db_path);
        let mut working = dirty.clone();
        for _ in 0..CONFLICT_RETRIES {
            let mut descriptors = BTreeMap::new();
            for name in working.record.file_names() {
                let Some(local) = working.files.get(name).cloned() else {
                    return Ok(None);
                };
                let descriptor = match local.descriptor {
                    Some(descriptor) => descriptor,
                    None => {
                        let path = files_dir.join(&local.sha256);
                        if !path.is_file() {
                            return Ok(None);
                        }
                        let descriptor = self.upload_saved_file(&path, local.length).await?;
                        let store = Storage::open(db_path).map_err(|err| SyncError::Serialization(err.to_string()))?;
                        store
                            .set_saved_descriptor(&working.record.id, name, descriptor.clone())
                            .map_err(|err| SyncError::Serialization(err.to_string()))?;
                        descriptor
                    }
                };
                descriptors.insert(name.to_string(), descriptor);
            }
            let envelope = RecordEnvelope {
                v: PROTOCOL_VERSION,
                files: descriptors,
                item: working.record.to_item(),
            };
            let json = serde_json::to_vec(&envelope).map_err(|err| SyncError::Serialization(err.to_string()))?;
            let sealed = seal_record(&json, &self.keys.account_id, &self.keys.data_key, SAVED_COLLECTION, &id_bytes)?;
            if (sealed.ciphertext.len() as u64) > self.server_info.max_record_bytes {
                return Err(SyncError::RecordTooLarge);
            }
            match self
                .client
                .put_record(
                    &self.keys,
                    SAVED_COLLECTION,
                    &working.record.id,
                    &sealed.write_salt,
                    sealed.ciphertext,
                    working.remote_position,
                )
                .await
            {
                Ok(position) => {
                    let store = Storage::open(db_path).map_err(|err| SyncError::Serialization(err.to_string()))?;
                    store
                        .mark_saved_synced(&working.record, position, &scope)
                        .map_err(|err| SyncError::Serialization(err.to_string()))?;
                    return Ok(Some(position));
                }
                Err(SyncApiError::Status {
                    status: 412,
                    conflict_record,
                    ..
                }) => {
                    let Some(current) = conflict_record else {
                        working.remote_position = None;
                        continue;
                    };
                    let DecodeResult::Ready(remote) = self.decode_saved_record(&current, &files_dir).await else {
                        return Err(SyncError::Serialization("the server's copy of a Saved item could not be read".to_string()));
                    };
                    let mut store = Storage::open(db_path).map_err(|err| SyncError::Serialization(err.to_string()))?;
                    store
                        .apply_pull_batch(&scope, &[], &[], &[], &[], &[remote], &[], &[], None)
                        .map_err(|err| SyncError::Serialization(err.to_string()))?;
                    let merged = store
                        .saved(&working.record.id)
                        .map_err(|err| SyncError::Serialization(err.to_string()))?
                        .ok_or_else(|| SyncError::Serialization("a Saved item went missing".to_string()))?;
                    if !merged.needs_sync {
                        return Ok(Some(current.position));
                    }
                    working = merged;
                }
                Err(err) => return Err(SyncError::Api(err)),
            }
        }
        Err(SyncError::Serialization(
            "too many version conflicts while uploading a Saved item".to_string(),
        ))
    }

    fn decode_notice_record(&self, rec: &RemoteRecord) -> Result<NoticeEntry, String> {
        let envelope = self.open_envelope_with(rec, true)?;
        NoticeEntry::from_item(&rec.id, &envelope.item)
    }

    pub fn open_notice(&self, id_hex: &str, salt: &str, ciphertext: &str) -> Result<notices::Notice, String> {
        let record = RemoteRecord {
            collection: NOTICES_COLLECTION.to_string(),
            id: id_hex.to_string(),
            position: 0,
            salt: salt.to_string(),
            ciphertext: ciphertext.to_string(),
        };
        match self.decode_notice_record(&record)? {
            NoticeEntry::Live(notice) => Ok(notice),
            NoticeEntry::Deleted { .. } => Err("a deleted notice".to_string()),
        }
    }

    /// Writes a notice. A notice never changes, so a record that is already on the server is left as it is,
    /// except that a deletion replaces the live copy.
    pub async fn upload_notice(&self, dirty: &DirtyNotice, db_path: &Path) -> Result<u64, SyncError> {
        let id_bytes = decode_hex_id(dirty.entry.id())?;
        let scope = self.account_scope();
        let envelope = RecordEnvelope {
            v: PROTOCOL_VERSION,
            files: BTreeMap::new(),
            item: dirty.entry.to_item(),
        };
        let json = serde_json::to_vec(&envelope).map_err(|err| SyncError::Serialization(err.to_string()))?;
        let sealed = seal_record(
            &json,
            &self.keys.account_id,
            &self.keys.data_key,
            NOTICES_COLLECTION,
            &id_bytes,
        )?;
        if (sealed.ciphertext.len() as u64) > self.server_info.max_record_bytes {
            return Err(SyncError::RecordTooLarge);
        }
        match self
            .client
            .put_record(
                &self.keys,
                NOTICES_COLLECTION,
                dirty.entry.id(),
                &sealed.write_salt,
                sealed.ciphertext,
                dirty.remote_position,
            )
            .await
        {
            Ok(position) => {
                match Storage::open(db_path) {
                    Ok(store) => {
                        if let Err(err) = store.mark_notice_synced(&dirty.entry, position, &scope) {
                            eprintln!("yank: could not mark a notice as sent: {err}");
                        }
                    }
                    Err(err) => eprintln!("yank: could not open the database to mark a notice as sent: {err}"),
                }
                Ok(position)
            }
            Err(SyncApiError::Status {
                status: 412,
                conflict_record: Some(current),
                ..
            }) => {
                // The server holds a copy already. Merging it here marks the notice for another write only when
                // ours (a deletion) wins over what the server holds.
                let remote = self
                    .decode_notice_record(&current)
                    .map_err(SyncError::Serialization)?;
                let mut store = Storage::open(db_path).map_err(|err| SyncError::Serialization(err.to_string()))?;
                store
                    .apply_pull_batch(&scope, &[], &[], &[], &[(remote, current.position)], &[], &[], &[], None)
                    .map_err(|err| SyncError::Serialization(err.to_string()))?;
                Ok(current.position)
            }
            Err(err) => Err(SyncError::Api(err)),
        }
    }

    fn decode_snippet_record(&self, rec: &RemoteRecord) -> DecodeResult<SnippetItem> {
        let id_bytes = match decode_hex_id(&rec.id) {
            Ok(id) => id,
            Err(err) => return DecodeResult::Failed(format!("invalid snippet id: {err}")),
        };
        let salt = match decode_fixed_b64::<KEY_SIZE>(&rec.salt) {
            Ok(s) => s,
            Err(err) => return DecodeResult::Failed(format!("invalid record salt: {err}")),
        };
        let ct = match URL_SAFE_NO_PAD.decode(&rec.ciphertext) {
            Ok(bytes) => bytes,
            Err(err) => return DecodeResult::Failed(format!("invalid ciphertext encoding: {err}")),
        };
        let plain = match open_record_for_account(
            &salt,
            &ct,
            &self.keys,
            &rec.collection,
            &id_bytes,
        ) {
            Ok(p) => p,
            Err(err) => return DecodeResult::Failed(format!("snippet decrypt failed: {err}")),
        };
        let envelope = match serde_json::from_slice::<RecordEnvelope>(&plain) {
            Ok(env) => env,
            Err(err) => return DecodeResult::Failed(format!("invalid envelope JSON: {err}")),
        };
        if envelope.v != PROTOCOL_VERSION || !envelope.files.is_empty() {
            return DecodeResult::Failed("invalid snippet envelope".to_string());
        }
        let Some(kind) = SavedKind::of_collection(&rec.collection) else {
            return DecodeResult::Failed("not a Saved collection".to_string());
        };
        let extras = extract_snippet_extras(&envelope.item);
        let wire = match serde_json::from_value::<SnippetWire>(envelope.item) {
            Ok(w) => w,
            Err(err) => return DecodeResult::Failed(format!("invalid snippet JSON: {err}")),
        };
        let content = match kind {
            SavedKind::Text => wire.text,
            SavedKind::Link => wire.address,
        };
        let Some(content) = content else {
            return DecodeResult::Failed("saved item has no content".to_string());
        };
        let keyword = wire.keyword.unwrap_or(SnippetFieldWire {
            value: None,
            changed_at: 0,
        });
        let group = wire.group.unwrap_or(SnippetFieldWire {
            value: None,
            changed_at: 0,
        });
        if wire.deleted.value
            && (!wire.name.value.is_empty()
                || keyword.value.is_some()
                || group.value.is_some()
                || !content.value.is_empty())
        {
            return DecodeResult::Failed("deleted snippet retained content".to_string());
        }
        DecodeResult::Ready(SnippetItem {
            id: rec.id.clone(),
            kind,
            created_at_ms: wire.created_at,
            title: wire.name.value,
            title_changed_at_ms: wire.name.changed_at,
            keyword: keyword.value.filter(|k| !k.is_empty()),
            keyword_changed_at_ms: keyword.changed_at,
            group: group.value.filter(|g| !g.is_empty()),
            group_changed_at_ms: group.changed_at,
            content: content.value,
            content_changed_at_ms: content.changed_at,
            deleted: wire.deleted.value,
            deleted_changed_at_ms: wire.deleted.changed_at,
            remote_position: Some(rec.position),
            needs_sync: false,
            account_scope: Some(self.account_scope()),
            remote_extras: extras,
        })
    }

    fn decode_settings_record(&self, rec: &RemoteRecord) -> DecodeResult<RemoteRetention> {
        let id_bytes = match decode_hex_id(&rec.id) {
            Ok(id) => id,
            Err(err) => return DecodeResult::Failed(format!("invalid settings id: {err}")),
        };
        let salt = match decode_fixed_b64::<KEY_SIZE>(&rec.salt) {
            Ok(s) => s,
            Err(err) => return DecodeResult::Failed(format!("invalid record salt: {err}")),
        };
        let ct = match URL_SAFE_NO_PAD.decode(&rec.ciphertext) {
            Ok(bytes) => bytes,
            Err(err) => return DecodeResult::Failed(format!("invalid ciphertext encoding: {err}")),
        };
        let plain = match open_record_for_account(
            &salt,
            &ct,
            &self.keys,
            &rec.collection,
            &id_bytes,
        ) {
            Ok(p) => p,
            Err(err) => return DecodeResult::Failed(format!("settings decrypt failed: {err}")),
        };
        let envelope = match serde_json::from_slice::<RecordEnvelope>(&plain) {
            Ok(env) => env,
            Err(err) => return DecodeResult::Failed(format!("invalid envelope JSON: {err}")),
        };
        if envelope.v != PROTOCOL_VERSION || !envelope.files.is_empty() {
            return DecodeResult::Failed("invalid settings envelope".to_string());
        }
        let json = match serde_json::to_string(&envelope.item) {
            Ok(json) => json,
            Err(err) => return DecodeResult::Failed(format!("invalid settings JSON: {err}")),
        };
        let wire = match serde_json::from_value::<SettingsWire>(envelope.item) {
            Ok(w) => w,
            Err(err) => return DecodeResult::Failed(format!("invalid settings JSON: {err}")),
        };
        let minutes = match (wire.retention_days, wire.retention_minutes) {
            (Some(days), _) if days < 0 => None,
            (Some(days), Some(minutes))
                if minutes >= 0 && (minutes + MINUTES_PER_DAY - 1) / MINUTES_PER_DAY == days =>
            {
                Some(minutes)
            }
            (Some(days), _) => days.checked_mul(MINUTES_PER_DAY),
            (None, _) => None,
        };
        let days = minutes
            .filter(|_| KNOWN_HISTORY_LIMITS.contains(&wire.history_limit))
            .map(|m| RetentionDays::from_minutes(m).days());
        DecodeResult::Ready(RemoteRetention {
            json,
            position: rec.position,
            updated_at: wire.updated_at,
            days,
        })
    }

    /// Publishes the "Keep clips for" choice when it was made here after the record the server holds, and the
    /// synced settings that changed here after it. The rest of the record stays as the server holds it.
    pub async fn upload_settings(&self, db_path: &Path) -> Result<bool, SyncError> {
        let scope = self.account_scope();
        let open = || Storage::open(db_path).map_err(|err| SyncError::Serialization(err.to_string()));
        let (days, chosen_at) = open()?.keep_for_state();
        let chosen_days = days.filter(|_| chosen_at > 0);
        let mut ignore_stored_position = false;

        for _ in 0..CONFLICT_RETRIES {
            let (local_fields, remote) = {
                let store = open()?;
                (store.synced_fields(), store.remote_keep_for(&scope))
            };
            let remote_item = remote
                .as_ref()
                .and_then(|(json, _)| serde_json::from_str::<serde_json::Value>(json).ok())
                .and_then(|item| match item {
                    serde_json::Value::Object(object) => Some(object),
                    _ => None,
                });
            let remote_stamp = remote_item
                .as_ref()
                .and_then(|item| item.get("updatedAt"))
                .and_then(serde_json::Value::as_i64)
                .map(to_millis);
            let retention_days = chosen_days.filter(|_| remote_stamp.is_none_or(|stamp| stamp < chosen_at));
            let changed_fields = local_fields.newer_than(remote_item.as_ref());
            if retention_days.is_none() && changed_fields.is_empty() {
                return Ok(false);
            }
            let base_position = remote
                .as_ref()
                .map(|(_, position)| *position)
                .filter(|position| *position > 0 && !ignore_stored_position);

            let mut item: serde_json::Map<String, serde_json::Value> = match retention_days {
                Some(days) => {
                    let wire = SettingsWire {
                        history_limit: PUBLISHED_HISTORY_LIMIT,
                        retention_minutes: Some(i64::from(days) * MINUTES_PER_DAY),
                        retention_days: Some(i64::from(days)),
                        updated_at: chosen_at,
                    };
                    match serde_json::to_value(&wire)
                        .map_err(|err| SyncError::Serialization(err.to_string()))?
                    {
                        serde_json::Value::Object(object) => object,
                        _ => serde_json::Map::new(),
                    }
                }
                None => remote_item
                    .iter()
                    .flatten()
                    .filter(|(key, _)| SETTINGS_KNOWN_KEYS.contains(&key.as_str()))
                    .map(|(key, value)| (key.clone(), value.clone()))
                    .collect(),
            };
            // A device that never chose the retention publishes one that no reader acts on.
            item.entry("historyLimit")
                .or_insert_with(|| serde_json::Value::from(PUBLISHED_HISTORY_LIMIT));
            item.entry("updatedAt").or_insert_with(|| serde_json::Value::from(0));
            for (key, value) in remote_item.iter().flatten() {
                if !SETTINGS_KNOWN_KEYS.contains(&key.as_str()) {
                    item.insert(key.clone(), value.clone());
                }
            }
            for (key, field) in changed_fields {
                item.insert(key.clone(), field.to_value());
            }
            let item_val = serde_json::Value::Object(item);
            let item_json = serde_json::to_string(&item_val)
                .map_err(|err| SyncError::Serialization(err.to_string()))?;
            let envelope = RecordEnvelope {
                v: PROTOCOL_VERSION,
                files: BTreeMap::new(),
                item: item_val,
            };
            let json = serde_json::to_vec(&envelope)
                .map_err(|err| SyncError::Serialization(err.to_string()))?;
            let sealed = seal_record(
                &json,
                &self.keys.account_id,
                &self.keys.data_key,
                SETTINGS_COLLECTION,
                &FIXED_RECORD_ID,
            )?;
            if (sealed.ciphertext.len() as u64) > self.server_info.max_record_bytes {
                return Err(SyncError::RecordTooLarge);
            }

            match self
                .client
                .put_record(
                    &self.keys,
                    SETTINGS_COLLECTION,
                    FIXED_RECORD_ID_HEX,
                    &sealed.write_salt,
                    sealed.ciphertext,
                    base_position,
                )
                .await
            {
                Ok(position) => {
                    open()?
                        .store_remote_keep_for(&scope, &item_json, position, None)
                        .map_err(|err| SyncError::Serialization(err.to_string()))?;
                    return Ok(true);
                }
                Err(SyncApiError::Status {
                    status: 412,
                    conflict_record,
                    ..
                }) => {
                    let Some(current) = conflict_record else {
                        ignore_stored_position = true;
                        continue;
                    };
                    match self.decode_settings_record(&current) {
                        DecodeResult::Ready(remote) => {
                            open()?
                                .store_remote_keep_for(
                                    &scope,
                                    &remote.json,
                                    remote.position,
                                    remote.days.map(|days| (days, remote.updated_at)),
                                )
                                .map_err(|err| SyncError::Serialization(err.to_string()))?;
                        }
                        DecodeResult::Failed(reason) => return Err(SyncError::Serialization(reason)),
                    }
                }
                Err(err) => return Err(SyncError::Api(err)),
            }
        }

        Err(SyncError::Serialization(
            "too many version conflicts while uploading settings".to_string(),
        ))
    }

    fn decode_device_wire(&self, rec: &RemoteRecord) -> Option<DeviceRecordWire> {
        let id_bytes = decode_hex_id(&rec.id).ok()?;
        let salt = decode_fixed_b64::<KEY_SIZE>(&rec.salt).ok()?;
        let ct = URL_SAFE_NO_PAD.decode(&rec.ciphertext).ok()?;
        let plain = open_record_for_account(
            &salt,
            &ct,
            &self.keys,
            &rec.collection,
            &id_bytes,
        )
        .ok()?;
        let envelope = serde_json::from_slice::<RecordEnvelope>(&plain).ok()?;
        if envelope.v != PROTOCOL_VERSION {
            return None;
        }
        serde_json::from_value::<DeviceRecordWire>(envelope.item).ok()
    }

    fn decode_device_record(&self, rec: &RemoteRecord) -> DecodeResult<SyncedDevice> {
        let id_bytes = match decode_hex_id(&rec.id) {
            Ok(id) => id,
            Err(err) => return DecodeResult::Failed(format!("invalid device id: {err}")),
        };
        let Some(dev) = self.decode_device_wire(rec) else {
            return DecodeResult::Failed("device decrypt or decode failed".to_string());
        };
        let decoded_id = match decode_device_bytes::<ID_SIZE>(&dev.id) {
            Ok(id) => id,
            Err(err) => return DecodeResult::Failed(format!("invalid device id bytes: {err}")),
        };
        if decoded_id != id_bytes {
            return DecodeResult::Failed("device id mismatch".to_string());
        }
        let request_hash = match &dev.request_hash.value {
            Some(encoded) => match decode_device_bytes::<KEY_SIZE>(encoded) {
                Ok(h) => Some(h),
                Err(_) => return DecodeResult::Failed("invalid device requestHash".to_string()),
            },
            None => None,
        };
        DecodeResult::Ready(SyncedDevice {
            id: id_bytes,
            id_hex: rec.id.clone(),
            name: dev.name.value,
            platform: dev.platform.value,
            changed_at: dev
                .name
                .changed_at
                .max(dev.platform.changed_at)
                .max(dev.request_hash.changed_at),
            request_hash,
        })
    }

    async fn download_and_open_file(&self, desc: &FileDescriptor) -> Result<Vec<u8>, SyncError> {
        let file_id_hex = descriptor_file_id_hex(desc)?;
        let stored = self.client.get_file(&self.keys, &file_id_hex).await?;
        Ok(open_file(&stored, desc)?)
    }
}

struct PlannedInboxClip {
    id: [u8; ID_SIZE],
    live: LiveClipWire,
    text_file: Option<Vec<u8>>,
    image_file: Option<Vec<u8>>,
}

enum InboxClipPutResult {
    Created,
    AlreadyExists,
    /// Not written this time, for a reason that may pass, so the item stays queued.
    Skipped,
    /// Never to be written: the server refused it, or it is too large. The item is deleted.
    Refused,
}

const INBOX_TOKEN_NAME_MAX_BYTES: usize = 64;

fn build_inbox_clips(
    item_id: &[u8; ID_SIZE],
    opened: &InboxPlaintext,
    server_kind: &str,
    server_source: &str,
) -> Option<Vec<PlannedInboxClip>> {
    let (kind, token_name) = inbox_attribution(opened, server_kind, server_source);
    if (!server_kind.is_empty() || !server_source.is_empty())
        && !matches!(kind.as_str(), "webhook" | "agent" | "email")
    {
        eprintln!("yank: inbox item listed an unknown kind; importing without that label");
    }
    let when_ms = opened.received_at.saturating_mul(1000);
    let source_label = inbox_source_label(&kind, &token_name, opened.sender.as_deref());

    if kind != "email" {
        if opened.text.is_empty() {
            return None;
        }
        return Some(vec![make_inbox_text_clip(
            *item_id,
            &opened.text,
            &source_label,
            when_ms,
        )]);
    }

    let mut clips = Vec::new();
    let mut attachment_clips = Vec::new();
    let mut other_notes = Vec::new();

    for (index, att) in opened.attachments.iter().enumerate() {
        let clip_id = inbox_attachment_id(item_id, index);
        let mime = att.mime.to_ascii_lowercase();
        if mime.starts_with("image/") {
            let live = LiveClipWire {
                clip_type: "image".to_string(),
                timestamp: when_ms,
                source_app: Some(source_label.clone()),
                text_content: None,
                has_text_file: false,
                has_image_file: true,
                has_rich_file: false,
                has_rich_content: false,
                is_pinned: false,
                is_bookmarked: false,
                tags: Vec::new(),
                ocr_text: None,
                is_truncated: false,
                original_size_bytes: Some(att.data.len() as i64),
                search_index: None,
                ai_tags: Vec::new(),
                ai_title: None,
                ai_enriched_at: None,
                modified_at: when_ms,
                device_origin: String::new(),
                device_name: None,
                annotation_clocks: None,
                source: None,
            };
            attachment_clips.push(PlannedInboxClip {
                id: clip_id,
                live,
                text_file: None,
                image_file: Some(att.data.clone()),
            });
        } else if (mime.starts_with("text/") || mime == "application/json")
            && let Ok(text) = std::str::from_utf8(&att.data)
            && !text.trim().is_empty()
        {
            attachment_clips.push(make_inbox_text_clip(clip_id, text, &source_label, when_ms));
        } else {
            other_notes.push(format!("[Attachment: {} ({})]", att.name, att.mime));
        }
    }

    let mut sections = Vec::new();
    if let Some(subject) = opened.title.as_deref().map(str::trim)
        && !subject.is_empty()
    {
        sections.push(subject.to_string());
    }
    let body = opened.text.trim();
    if !body.is_empty() {
        sections.push(body.to_string());
    }
    if !other_notes.is_empty() {
        sections.push(other_notes.join("\n"));
    }

    if !sections.is_empty() {
        clips.push(make_inbox_text_clip(
            *item_id,
            &sections.join("\n\n"),
            &source_label,
            when_ms,
        ));
    }
    clips.extend(attachment_clips);
    Some(clips)
}

fn inbox_attribution(opened: &InboxPlaintext, server_kind: &str, server_source: &str) -> (String, String) {
    if server_kind.is_empty() && server_source.is_empty() {
        (opened.kind.clone(), opened.source.clone())
    } else {
        (server_kind.to_string(), server_source.to_string())
    }
}

fn valid_inbox_token_name(name: &str) -> bool {
    (1..=INBOX_TOKEN_NAME_MAX_BYTES).contains(&name.len())
        && name.chars().all(|c| {
            let code = u32::from(c);
            code >= 0x20 && code != 0x7f
        })
}

fn inbox_source_label(kind: &str, token_name: &str, sender: Option<&str>) -> String {
    if kind == "email" {
        if let Some(from) = sender.map(str::trim).filter(|from| !from.is_empty()) {
            return format!("From email · {from}");
        }
        return "From email".to_string();
    }
    if kind == "webhook" || kind == "agent" {
        if valid_inbox_token_name(token_name) {
            return format!("From {kind} · {token_name}");
        }
        return format!("From {kind}");
    }
    if valid_inbox_token_name(token_name) {
        if token_name.starts_with("From ") {
            return token_name.to_string();
        }
        return format!("From {token_name}");
    }
    "From inbox".to_string()
}

fn make_inbox_text_clip(
    id: [u8; ID_SIZE],
    text: &str,
    source_label: &str,
    when_ms: i64,
) -> PlannedInboxClip {
    let bytes = text.as_bytes();
    let (inline_text, text_file, has_text_file, original_size_bytes) =
        if bytes.len() <= INLINE_TEXT_LIMIT {
            (Some(text.to_string()), None, false, None)
        } else {
            let preview: String = text.chars().take(PREVIEW_CHARS).collect();
            (
                Some(preview),
                Some(bytes.to_vec()),
                true,
                Some(bytes.len() as i64),
            )
        };

    let live = LiveClipWire {
        clip_type: "text".to_string(),
        timestamp: when_ms,
        source_app: Some(source_label.to_string()),
        text_content: inline_text,
        has_text_file,
        has_image_file: false,
        has_rich_file: false,
        has_rich_content: false,
        is_pinned: false,
        is_bookmarked: false,
        tags: Vec::new(),
        ocr_text: None,
        is_truncated: false,
        original_size_bytes,
        search_index: None,
        ai_tags: Vec::new(),
        ai_title: None,
        ai_enriched_at: None,
        modified_at: when_ms,
        device_origin: String::new(),
        device_name: None,
        annotation_clocks: None,
        source: None,
    };
    PlannedInboxClip {
        id,
        live,
        text_file,
        image_file: None,
    }
}

fn recovery_sign_in_error(err: SyncApiError) -> SyncError {
    if err.is_account_gone() || err.is_invalid_grant() {
        SyncError::NoAccountForRecoveryKey
    } else {
        SyncError::Api(err)
    }
}

fn is_fatal_inbox_error(err: &SyncError) -> bool {
    matches!(err, SyncError::Api(api) if api.is_fatal_sync())
}

/// What a failed upload that is not fatal means for an inbox item: a file the server cannot take or refuses will
/// never go through, and any other failure may pass.
fn upload_outcome(err: &SyncError) -> InboxClipPutResult {
    match err {
        SyncError::FileTooLarge | SyncError::Api(_) => InboxClipPutResult::Refused,
        _ => InboxClipPutResult::Skipped,
    }
}

fn merge_device_wire(
    incumbent: &DeviceRecordWire,
    desired: &DeviceRecordWire,
    now: u64,
    new_req_hash: Option<&str>,
) -> DeviceRecordWire {
    let bump = |prev: u64| now.max(prev.saturating_add(1));
    let name = if incumbent.name.value == desired.name.value {
        incumbent.name.clone()
    } else {
        DeviceField {
            value: desired.name.value.clone(),
            changed_at: bump(incumbent.name.changed_at),
        }
    };
    let platform = if incumbent.platform.value == desired.platform.value {
        incumbent.platform.clone()
    } else {
        DeviceField {
            value: desired.platform.value.clone(),
            changed_at: bump(incumbent.platform.changed_at),
        }
    };
    let request_hash = match new_req_hash {
        Some(hash) if incumbent.request_hash.value.as_deref() != Some(hash) => DeviceField {
            value: Some(hash.to_string()),
            changed_at: bump(incumbent.request_hash.changed_at),
        },
        _ => incumbent.request_hash.clone(),
    };
    DeviceRecordWire {
        v: PROTOCOL_VERSION,
        id: desired.id.clone(),
        name,
        platform,
        push_handle: incumbent.push_handle.clone(),
        request_hash,
        receives_clips: incumbent.receives_clips.clone(),
    }
}

fn extract_source_extras(
    item: &serde_json::Value,
) -> Option<serde_json::Map<String, serde_json::Value>> {
    const KNOWN: &[&str] = &["address", "changedAt"];
    let source = item
        .get("clip")
        .and_then(|clip| clip.get("source"))
        .and_then(|source| source.as_object())?;
    let mut extras = serde_json::Map::new();
    for (key, value) in source {
        if !KNOWN.contains(&key.as_str()) {
            extras.insert(key.clone(), value.clone());
        }
    }
    if extras.is_empty() { None } else { Some(extras) }
}

fn attach_source_extras(
    item: &mut serde_json::Value,
    extras: &Option<serde_json::Map<String, serde_json::Value>>,
) {
    let Some(extras) = extras else {
        return;
    };
    let Some(source) = item
        .get_mut("clip")
        .and_then(|clip| clip.get_mut("source"))
        .and_then(|source| source.as_object_mut())
    else {
        return;
    };
    for (key, value) in extras {
        if key != "address" && key != "changedAt" {
            source.entry(key.clone()).or_insert_with(|| value.clone());
        }
    }
}

fn extract_clip_extras(
    item: &serde_json::Value,
) -> Option<serde_json::Map<String, serde_json::Value>> {
    const TOP_KNOWN: &[&str] = &["deletedAt", "clip"];
    const CLIP_KNOWN: &[&str] = &[
        "type",
        "timestamp",
        "sourceApp",
        "textContent",
        "hasTextFile",
        "hasImageFile",
        "hasRichFile",
        "hasRichContent",
        "isPinned",
        "isBookmarked",
        "tags",
        "ocrText",
        "isTruncated",
        "originalSizeBytes",
        "searchIndex",
        "aiTags",
        "aiTitle",
        "aiEnrichedAt",
        "modifiedAt",
        "deviceOrigin",
        "annotationClocks",
        "source",
    ];
    let obj = item.as_object()?;
    let mut extras = serde_json::Map::new();
    for (k, v) in obj {
        if !TOP_KNOWN.contains(&k.as_str()) {
            extras.insert(k.clone(), v.clone());
        }
    }
    if let Some(clip_obj) = obj.get("clip").and_then(|v| v.as_object()) {
        let mut clip_extras = serde_json::Map::new();
        for (k, v) in clip_obj {
            if !CLIP_KNOWN.contains(&k.as_str()) {
                clip_extras.insert(k.clone(), v.clone());
            }
        }
        if !clip_extras.is_empty() {
            extras.insert("clip".to_string(), serde_json::Value::Object(clip_extras));
        }
    }
    if extras.is_empty() {
        None
    } else {
        Some(extras)
    }
}

fn extract_snippet_extras(
    item: &serde_json::Value,
) -> Option<serde_json::Map<String, serde_json::Value>> {
    const KNOWN: &[&str] = &["createdAt", "name", "keyword", "group", "text", "address", "deleted"];
    let obj = item.as_object()?;
    let mut extras = serde_json::Map::new();
    for (k, v) in obj {
        if !KNOWN.contains(&k.as_str()) {
            extras.insert(k.clone(), v.clone());
        }
    }
    if extras.is_empty() {
        None
    } else {
        Some(extras)
    }
}

fn merge_json_extras(
    target: &mut serde_json::Value,
    extras: &serde_json::Map<String, serde_json::Value>,
) {
    let Some(obj) = target.as_object_mut() else {
        return;
    };
    for (k, v) in extras {
        match (obj.get_mut(k), v) {
            (Some(existing), serde_json::Value::Object(sub_extras))
                if existing.is_object() =>
            {
                merge_json_extras(existing, sub_extras);
            }
            (None, _) => {
                obj.insert(k.clone(), v.clone());
            }
            _ => {}
        }
    }
}

const PARTIAL_EXTENSION: &str = "part";
const SEALED_EXTENSION: &str = "sealed";
const PENDING_EXTENSION: &str = "pending";
const PARTIAL_CONTENT_STATUS: u16 = 206;
/// How much of a file is read and sealed at once: four chunks.
const FILE_READ_PIECE: usize = 4 * FILE_CHUNK_SIZE;
const PRIVATE_FILE_MODE: u32 = 0o600;
const SERVER_ERROR_STATUS: u16 = 500;

/// Whether an upload that failed with `err` can carry on later from what the server already holds.
fn may_resume(err: &SyncApiError) -> bool {
    match err {
        SyncApiError::Unreachable | SyncApiError::Http(_) => true,
        SyncApiError::Status { status, .. } => *status >= SERVER_ERROR_STATUS,
        _ => false,
    }
}

/// The descriptor of an upload that broke off, when its note is whole and belongs to `source`.
async fn pending_upload(source: &Path, pending_path: &Path, length: u64) -> Option<FileDescriptor> {
    let note = match tokio::fs::read(pending_path).await {
        Ok(note) => note,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return None,
        Err(err) => {
            eprintln!("yank: could not read the note of an upload that broke off: {err}");
            return None;
        }
    };
    let descriptor: FileDescriptor = match serde_json::from_slice(&note) {
        Ok(descriptor) => descriptor,
        Err(err) => {
            eprintln!("yank: the note of an upload that broke off is unreadable: {err}");
            return None;
        }
    };
    let plain_hash = URL_SAFE_NO_PAD.decode(&descriptor.sha256).ok().map(hex::encode);
    let source_name = source.file_name().and_then(|name| name.to_str());
    (descriptor.length as u64 == length
        && descriptor_file_id_hex(&descriptor).is_ok()
        && plain_hash.as_deref() == source_name)
        .then_some(descriptor)
}

/// Writes the id and key of a file being sent next to it, so that an upload that breaks off can carry on.
async fn write_pending(path: &Path, descriptor: &FileDescriptor) -> Result<(), SyncError> {
    let note = serde_json::to_vec(descriptor).map_err(|err| SyncError::Serialization(err.to_string()))?;
    let path = path.to_path_buf();
    tokio::task::spawn_blocking(move || {
        use std::io::Write;
        use std::os::unix::fs::OpenOptionsExt;
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(PRIVATE_FILE_MODE)
            .open(&path)?;
        file.write_all(&note)?;
        file.sync_all()
    })
    .await
    .map_err(|err| SyncError::FileIo(err.to_string()))?
    .map_err(file_io)
}

fn file_io(err: std::io::Error) -> SyncError {
    SyncError::FileIo(err.to_string())
}

/// Removes a temporary file. One that is already gone is fine; any other failure is worth a line.
async fn discard(path: &Path) {
    if let Err(err) = tokio::fs::remove_file(path).await
        && err.kind() != std::io::ErrorKind::NotFound
    {
        eprintln!("yank: could not remove a temporary file: {err}");
    }
}

/// Opens the partial download, keeps its whole chunks except the last one the file would have, and hands those
/// to the opener. The file is left positioned at its end, ready for the rest.
fn open_partial(path: &Path, opener: &mut FileOpener, chunks: usize) -> Result<std::fs::File, SyncError> {
    use std::io::{Read, Seek, SeekFrom};
    use std::os::unix::fs::OpenOptionsExt;
    let mut file = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(PRIVATE_FILE_MODE)
        .open(path)
        .map_err(file_io)?;
    let on_disk = file.metadata().map_err(file_io)?.len();
    // The last chunk is always fetched again, so a file that is not whole never passes as one.
    let keep_chunks = usize::try_from(on_disk / FILE_CHUNK_SIZE as u64)
        .unwrap_or(usize::MAX)
        .min(chunks.saturating_sub(1));
    let keep = (keep_chunks * FILE_CHUNK_SIZE) as u64;
    file.set_len(keep).map_err(file_io)?;
    let mut piece = vec![0u8; FILE_READ_PIECE];
    let mut left = keep;
    while left > 0 {
        let take = usize::try_from(left).unwrap_or(FILE_READ_PIECE).min(FILE_READ_PIECE);
        file.read_exact(&mut piece[..take]).map_err(file_io)?;
        opener.resume(&piece[..take])?;
        left -= take as u64;
    }
    file.seek(SeekFrom::End(0)).map_err(file_io)?;
    Ok(file)
}

/// Reads the file at `from` once for its hash and gives it a new id and key.
fn describe_source(from: &Path, length: u64) -> Result<FileDescriptor, SyncError> {
    use sha2::{Digest, Sha256};
    use std::io::Read;
    let mut input = std::fs::File::open(from).map_err(file_io)?;
    if input.metadata().map_err(file_io)?.len() != length {
        return Err(SyncError::FileIo("the file changed while it was being sent".to_string()));
    }
    let size = usize::try_from(length).map_err(|_| SyncError::FileTooLarge)?;
    let mut hasher = Sha256::new();
    let mut piece = vec![0u8; FILE_READ_PIECE];
    let mut left = size;
    while left > 0 {
        let take = left.min(FILE_READ_PIECE);
        input.read_exact(&mut piece[..take]).map_err(file_io)?;
        hasher.update(&piece[..take]);
        left -= take;
    }
    Ok(describe_file(size, &hasher.finalize().into()))
}

/// Seals the file at `from` into `to`, four chunks at a time.
fn seal_to_file(from: &Path, to: &Path, length: u64) -> Result<FileDescriptor, SyncError> {
    use std::io::{Read, Write};
    use std::os::unix::fs::OpenOptionsExt;
    let mut input = std::fs::File::open(from).map_err(file_io)?;
    if input.metadata().map_err(file_io)?.len() != length {
        return Err(SyncError::FileIo("the file changed while it was being sent".to_string()));
    }
    let mut output = std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(PRIVATE_FILE_MODE)
        .open(to)
        .map_err(file_io)?;
    let size = usize::try_from(length).map_err(|_| SyncError::FileTooLarge)?;
    let mut sealer = FileSealer::new(size);
    let mut piece = vec![0u8; FILE_READ_PIECE];
    let mut left = size;
    loop {
        let take = left.min(FILE_READ_PIECE);
        input.read_exact(&mut piece[..take]).map_err(file_io)?;
        output.write_all(&sealer.seal(&piece[..take])?).map_err(file_io)?;
        left -= take;
        if left == 0 {
            break;
        }
    }
    output.sync_all().map_err(file_io)?;
    Ok(sealer.finish()?)
}

fn descriptor_file_id_hex(desc: &FileDescriptor) -> Result<String, SyncError> {
    let bytes = URL_SAFE_NO_PAD
        .decode(&desc.id)
        .map_err(|_| CryptoError::InvalidLength)?;
    if bytes.len() != ID_SIZE {
        return Err(SyncError::Crypto(CryptoError::InvalidLength));
    }
    Ok(hex::encode(bytes))
}

fn decode_hex_id(id_hex: &str) -> Result<[u8; ID_SIZE], SyncError> {
    let bytes = hex::decode(id_hex).map_err(|_| CryptoError::InvalidLength)?;
    let arr: [u8; ID_SIZE] = bytes.try_into().map_err(|_| CryptoError::InvalidLength)?;
    Ok(arr)
}

fn decode_fixed_b64<const N: usize>(encoded: &str) -> Result<[u8; N], SyncError> {
    let bytes = URL_SAFE_NO_PAD
        .decode(encoded)
        .map_err(|_| CryptoError::InvalidLength)?;
    let arr: [u8; N] = bytes.try_into().map_err(|_| CryptoError::InvalidLength)?;
    Ok(arr)
}

fn decode_device_bytes<const N: usize>(encoded: &str) -> Result<[u8; N], SyncError> {
    let bytes = BASE64_STANDARD
        .decode(encoded)
        .or_else(|_| URL_SAFE_NO_PAD.decode(encoded))
        .map_err(|_| CryptoError::InvalidLength)?;
    let arr: [u8; N] = bytes.try_into().map_err(|_| CryptoError::InvalidLength)?;
    Ok(arr)
}

fn normalize_code_input(raw: &str) -> String {
    raw.chars()
        .filter(|c| !matches!(c, ' ' | '-' | '\n' | '\r' | '\t' | '·'))
        .map(|c| match c.to_ascii_uppercase() {
            'O' => '0',
            'I' | 'L' => '1',
            other => other,
        })
        .collect()
}

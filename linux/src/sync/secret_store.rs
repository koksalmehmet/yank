// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use crate::sync::crypto::{DeviceSigningKey, SEED_SIZE, is_key_chain_size, random_bytes};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::fmt;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};

const SECRET_APP_ATTR: &str = "app.yank.Yank";
const SECRET_KIND_SEED: &str = "sync-seed";
const SECRET_KIND_DEVICE_KEY: &str = "sync-device-key";
const SECRET_KIND_WRAP_SECRET: &str = "sync-wrap-secret";
const SECRET_KIND_PENDING_CHAIN: &str = "sync-pending-chain";
const SECRET_KIND_UNSAVED_RECOVERY: &str = "sync-unsaved-recovery";
const SECRET_KIND_GRANT: &str = "sync-grant";
const SECRET_KIND_HEADERS: &str = "sync-headers";
const SECRET_KIND_PROVIDER_KEY: &str = "speech-provider-key";
const SECRET_LABEL: &str = "Yank Sync Account Seed";
const DEVICE_KEY_LABEL: &str = "Yank Sync Device Key";
const WRAP_SECRET_LABEL: &str = "Yank Sync Device Wrap Secret";
const PENDING_CHAIN_LABEL: &str = "Yank Sync Pending Key Chain";
const UNSAVED_RECOVERY_LABEL: &str = "Yank Sync Unsaved Recovery Key";
const GRANT_LABEL: &str = "Yank Sync Grant";
const HEADERS_LABEL: &str = "Yank Sync Headers";
const PROVIDER_KEY_LABEL: &str = "Yank Speech Provider Key";

pub const MAX_CUSTOM_HEADERS: usize = 8;
pub const MAX_HEADER_VALUE_BYTES: usize = 4096;

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CustomHeader {
    pub name: String,
    pub value: String,
}

impl fmt::Debug for CustomHeader {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("CustomHeader")
            .field("name", &self.name)
            .finish_non_exhaustive()
    }
}

pub fn validate_custom_header(name: &str, value: &str) -> Result<(), &'static str> {
    if name.is_empty() || !name.bytes().all(is_http_tchar) {
        return Err("Invalid header name.");
    }
    if is_reserved_header_name(name) {
        return Err("That header name is not allowed.");
    }
    if value.is_empty() || value.trim_matches(' ').is_empty() {
        return Err("Header value cannot be empty.");
    }
    if value.len() > MAX_HEADER_VALUE_BYTES {
        return Err("Header value must be at most 4096 bytes.");
    }
    if !value.bytes().all(|byte| (0x20..=0x7e).contains(&byte)) {
        return Err("Header value must contain only visible ASCII characters and spaces.");
    }
    Ok(())
}

pub fn validate_custom_headers(headers: &[CustomHeader]) -> Result<(), &'static str> {
    if headers.len() > MAX_CUSTOM_HEADERS {
        return Err("At most 8 headers are allowed.");
    }
    for (index, header) in headers.iter().enumerate() {
        validate_custom_header(&header.name, &header.value)?;
        if headers[..index]
            .iter()
            .any(|earlier| earlier.name.eq_ignore_ascii_case(&header.name))
        {
            return Err("Each header name can be used only once.");
        }
    }
    Ok(())
}

fn is_http_tchar(byte: u8) -> bool {
    byte.is_ascii_alphanumeric()
        || matches!(
            byte,
            b'!' | b'#'
                | b'$'
                | b'%'
                | b'&'
                | b'\''
                | b'*'
                | b'+'
                | b'-'
                | b'.'
                | b'^'
                | b'_'
                | b'`'
                | b'|'
                | b'~'
        )
}

fn is_reserved_header_name(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    matches!(
        lower.as_str(),
        "authorization"
            | "dpop"
            | "host"
            | "content-type"
            | "content-length"
            | "content-encoding"
            | "transfer-encoding"
            | "connection"
            | "cookie"
            | "keep-alive"
            | "te"
            | "trailer"
            | "upgrade"
            | "expect"
            | "origin"
            | "if-match"
            | "if-none-match"
            | "if-modified-since"
            | "if-unmodified-since"
            | "if-range"
            | "range"
            | "yank-enrol"
            | "yank-oidc"
            | "yank-local-session"
            | "yank-salt"
            | "yank-epoch"
    ) || lower.starts_with("sec-")
        || lower.starts_with("proxy-")
}

static GRANT_GENERATION: AtomicU64 = AtomicU64::new(0);

#[derive(Clone, Serialize, Deserialize)]
pub struct StoredGrant {
    pub account_id_hex: String,
    pub access_token: String,
    pub expires_at: u64,
    pub refresh_token: String,
    pub grant_id: String,
    pub device_name: String,
    pub server_address: String,
    pub key_thumbprint_hex: String,
}

struct SessionSecrets {
    device_keys: HashMap<String, DeviceSigningKey>,
    grants: HashMap<String, StoredGrant>,
    grant_suppressed: HashSet<String>,
    session_only_servers: HashSet<String>,
    session_seeds: HashMap<String, Vec<u8>>,
    wrap_secrets: HashMap<String, [u8; SEED_SIZE]>,
    seed_epoch: u64,
    headers: Option<StoredHeaders>,
    headers_epoch: u64,
}

#[derive(Debug)]
pub enum SecretStoreError {
    Backend(String),
    InvalidSeedLength,
    InvalidHeader(&'static str),
    UnreadableHeaders,
    Superseded,
}

impl fmt::Display for SecretStoreError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Backend(msg) => write!(f, "Secret Service unavailable: {msg}"),
            Self::InvalidSeedLength => f.write_str("stored sync seed has an invalid length"),
            Self::InvalidHeader(msg) => f.write_str(msg),
            Self::UnreadableHeaders => f.write_str("saved sync headers could not be read"),
            Self::Superseded => f.write_str("sync account was removed before the seed was stored"),
        }
    }
}

impl std::error::Error for SecretStoreError {}

fn scoped_seed_attributes<'a>(
    server_address: &'a str,
    account_id_hex: &'a str,
) -> HashMap<&'static str, &'a str> {
    HashMap::from([
        ("application", SECRET_APP_ATTR),
        ("kind", SECRET_KIND_SEED),
        ("server", server_address),
        ("account", account_id_hex),
    ])
}

fn unscoped_seed_attributes() -> HashMap<&'static str, &'static str> {
    HashMap::from([("application", SECRET_APP_ATTR), ("kind", SECRET_KIND_SEED)])
}

/// Stores the account's key chain: one 20-byte key for an account that never changed its key, up to 16.
pub async fn store_seed(
    server_address: &str,
    account_id_hex: &str,
    chain: &[u8],
) -> Result<(), SecretStoreError> {
    if !is_key_chain_size(chain.len()) {
        return Err(SecretStoreError::InvalidSeedLength);
    }
    let _gate = seed_gate().lock().await;
    let key = seed_key(server_address, account_id_hex);
    let epoch = {
        let mut guard = session_lock();
        guard.seed_epoch = guard.seed_epoch.wrapping_add(1);
        guard.session_seeds.insert(key.clone(), chain.to_vec());
        guard.seed_epoch
    };
    if seed_epoch_now() != epoch {
        forget_session_seed(&key);
        return Err(SecretStoreError::Superseded);
    }
    let keyring = match oo7::Keyring::new().await {
        Ok(keyring) => keyring,
        Err(err) => return Err(SecretStoreError::Backend(err.to_string())),
    };
    if seed_epoch_now() != epoch {
        forget_session_seed(&key);
        return Err(SecretStoreError::Superseded);
    }
    delete_unscoped_seeds(&keyring).await?;
    if seed_epoch_now() != epoch {
        forget_session_seed(&key);
        return Err(SecretStoreError::Superseded);
    }
    let attrs = scoped_seed_attributes(server_address, account_id_hex);
    let written = keyring
        .create_item(SECRET_LABEL, &attrs, chain, true)
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()));
    if seed_epoch_now() != epoch {
        let _ = keyring.delete(&attrs).await;
        forget_session_seed(&key);
        return Err(SecretStoreError::Superseded);
    }
    written
}

pub async fn load_seed(
    server_address: &str,
    account_id_hex: &str,
) -> Result<Option<Vec<u8>>, SecretStoreError> {
    if let Some(chain) = remembered_session_seed(server_address, account_id_hex) {
        return Ok(Some(chain));
    }
    let keyring = oo7::Keyring::new()
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    let attrs = scoped_seed_attributes(server_address, account_id_hex);
    let items = keyring
        .search_items(&attrs)
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    let Some(item) = items.into_iter().next() else {
        return Ok(None);
    };
    let secret = item
        .secret()
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    let bytes = secret.as_bytes();
    if !is_key_chain_size(bytes.len()) {
        return Err(SecretStoreError::InvalidSeedLength);
    }
    Ok(Some(bytes.to_vec()))
}

/// The 20-byte secret that this device's wrap key pair comes from. It is made once, kept in the keyring and
/// never sent. A keyring that cannot be read is an error: a new secret would replace the registered wrap key.
pub async fn load_or_create_wrap_secret(server_address: &str) -> Result<[u8; SEED_SIZE], SecretStoreError> {
    let _gate = wrap_gate().lock().await;
    if let Some(secret) = session_lock().wrap_secrets.get(server_address).copied() {
        return Ok(secret);
    }
    let keyring = oo7::Keyring::new()
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    let attrs = wrap_secret_attributes(server_address);
    let items = keyring
        .search_items(&attrs)
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    let stored = match items.into_iter().next() {
        Some(item) => Some(
            item.secret()
                .await
                .map_err(|err| SecretStoreError::Backend(err.to_string()))?,
        ),
        None => None,
    };
    let secret: [u8; SEED_SIZE] = match stored {
        Some(stored) => stored
            .as_bytes()
            .try_into()
            .map_err(|_| SecretStoreError::InvalidSeedLength)?,
        None => {
            let created = random_bytes::<SEED_SIZE>();
            keyring
                .create_item(WRAP_SECRET_LABEL, &attrs, created.as_slice(), true)
                .await
                .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
            created
        }
    };
    session_lock()
        .wrap_secrets
        .insert(server_address.to_string(), secret);
    Ok(secret)
}

pub fn grant_generation() -> u64 {
    GRANT_GENERATION.load(Ordering::SeqCst)
}

pub async fn load_or_create_device_key(server_address: &str) -> Result<DeviceSigningKey, SecretStoreError> {
    let _gate = device_gate().lock().await;
    let cached = session_lock().device_keys.get(server_address).cloned();
    if let Some(key) = cached {
        return Ok(key);
    }
    match read_device_key(server_address).await {
        Ok(Some(key)) => {
            remember_device_key(server_address, &key);
            Ok(key)
        }
        Ok(None) => Ok(install_device_key(server_address, true).await),
        Err(_) => Ok(install_device_key(server_address, false).await),
    }
}

/// Keeps the key chain of a rotation this device is about to send, until it knows how the rotation ended.
pub async fn store_pending_chain(server_address: &str, chain: &[u8]) -> Result<(), SecretStoreError> {
    if !is_key_chain_size(chain.len()) {
        return Err(SecretStoreError::InvalidSeedLength);
    }
    let keyring = oo7::Keyring::new()
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    keyring
        .create_item(PENDING_CHAIN_LABEL, &pending_chain_attributes(server_address), chain, true)
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))
}

/// The key chain of a rotation that was started and not yet settled, if there is one.
pub async fn load_pending_chain(server_address: &str) -> Result<Option<Vec<u8>>, SecretStoreError> {
    let keyring = oo7::Keyring::new()
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    let items = keyring
        .search_items(&pending_chain_attributes(server_address))
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    let Some(item) = items.into_iter().next() else {
        return Ok(None);
    };
    let secret = item
        .secret()
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    let bytes = secret.as_bytes();
    if !is_key_chain_size(bytes.len()) {
        return Err(SecretStoreError::InvalidSeedLength);
    }
    Ok(Some(bytes.to_vec()))
}

pub async fn delete_pending_chain(server_address: &str) -> Result<(), SecretStoreError> {
    let keyring = oo7::Keyring::new()
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    keyring
        .delete(&pending_chain_attributes(server_address))
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))
}

/// Keeps a recovery key the person has not yet confirmed saving. It is stored before the server hears of the key,
/// so a crash cannot leave the server trusting a key that no one has.
pub async fn store_unsaved_recovery(server_address: &str, recovery: &[u8; SEED_SIZE]) -> Result<(), SecretStoreError> {
    let keyring = oo7::Keyring::new()
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    keyring
        .create_item(UNSAVED_RECOVERY_LABEL, &unsaved_recovery_attributes(server_address), recovery, true)
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))
}

/// The recovery key that was made and not yet confirmed saved, if there is one.
pub async fn load_unsaved_recovery(server_address: &str) -> Result<Option<[u8; SEED_SIZE]>, SecretStoreError> {
    let keyring = oo7::Keyring::new()
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    let items = keyring
        .search_items(&unsaved_recovery_attributes(server_address))
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    let Some(item) = items.into_iter().next() else {
        return Ok(None);
    };
    let secret = item
        .secret()
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    let recovery: [u8; SEED_SIZE] = secret
        .as_bytes()
        .try_into()
        .map_err(|_| SecretStoreError::InvalidSeedLength)?;
    Ok(Some(recovery))
}

pub async fn delete_unsaved_recovery(server_address: &str) -> Result<(), SecretStoreError> {
    let keyring = oo7::Keyring::new()
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    keyring
        .delete(&unsaved_recovery_attributes(server_address))
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))
}

pub async fn store_provider_key(key: &str) -> Result<(), SecretStoreError> {
    let keyring = oo7::Keyring::new()
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    keyring
        .create_item(PROVIDER_KEY_LABEL, &provider_key_attributes(), key.as_bytes(), true)
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))
}

pub async fn load_provider_key() -> Result<Option<String>, SecretStoreError> {
    let keyring = oo7::Keyring::new()
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    let items = keyring
        .search_items(&provider_key_attributes())
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    let Some(item) = items.into_iter().next() else {
        return Ok(None);
    };
    let secret = item
        .secret()
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    String::from_utf8(secret.as_bytes().to_vec())
        .map(Some)
        .map_err(|_| SecretStoreError::Backend("the saved provider key is not text".to_string()))
}

pub async fn delete_provider_key() -> Result<(), SecretStoreError> {
    let keyring = oo7::Keyring::new()
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    keyring
        .delete(&provider_key_attributes())
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))
}

fn provider_key_attributes() -> HashMap<&'static str, &'static str> {
    HashMap::from([
        ("application", SECRET_APP_ATTR),
        ("kind", SECRET_KIND_PROVIDER_KEY),
    ])
}

/// True when the keyring cannot keep this server's secrets, so they last only until the app closes.
pub fn is_session_only(server_address: &str) -> bool {
    session_lock().session_only_servers.contains(server_address)
}

pub fn mark_session_only(server_address: &str) {
    if server_address.is_empty() {
        return;
    }
    session_lock()
        .session_only_servers
        .insert(server_address.to_string());
}

pub fn begin_account_removal(account_id_hex: &str) -> u64 {
    let _gate = grant_gate().blocking_lock();
    let _generation = GRANT_GENERATION.fetch_add(1, Ordering::SeqCst) + 1;
    let mut guard = session_lock();
    if !account_id_hex.is_empty() {
        guard.grants.remove(account_id_hex);
        guard.grant_suppressed.insert(account_id_hex.to_string());
        let suffix = format!("\n{account_id_hex}");
        guard
            .session_seeds
            .retain(|key, _| !key.ends_with(suffix.as_str()));
    }
    guard.seed_epoch = guard.seed_epoch.wrapping_add(1);
    guard.seed_epoch
}

pub async fn load_grant(account_id_hex: &str) -> Result<Option<StoredGrant>, SecretStoreError> {
    if let Some(cached) = cached_grant(account_id_hex) {
        return Ok(cached);
    }
    let read = read_grant(account_id_hex).await;
    let _gate = grant_gate().lock().await;
    if let Some(cached) = cached_grant(account_id_hex) {
        return Ok(cached);
    }
    match read {
        Ok(Some(grant)) => {
            let mut guard = session_lock();
            if guard.grant_suppressed.contains(account_id_hex) {
                return Ok(None);
            }
            guard.grants.insert(account_id_hex.to_string(), grant.clone());
            Ok(Some(grant))
        }
        _ => Ok(None),
    }
}

pub async fn save_grant(grant: &StoredGrant, generation: u64) -> Result<(), SecretStoreError> {
    let session_only = {
        let _gate = grant_gate().lock().await;
        if generation != GRANT_GENERATION.load(Ordering::SeqCst) {
            return Ok(());
        }
        let mut guard = session_lock();
        guard.grant_suppressed.remove(&grant.account_id_hex);
        guard
            .grants
            .insert(grant.account_id_hex.clone(), grant.clone());
        guard.session_only_servers.contains(&grant.server_address)
    };
    if session_only {
        return Ok(());
    }
    let _ = delete_grant_item(&grant.account_id_hex).await;
    let _ = write_grant(grant).await;
    let stale = {
        let _gate = grant_gate().lock().await;
        if generation == GRANT_GENERATION.load(Ordering::SeqCst) {
            false
        } else {
            let mut guard = session_lock();
            guard.grants.remove(&grant.account_id_hex);
            guard.grant_suppressed.insert(grant.account_id_hex.clone());
            true
        }
    };
    if stale {
        let _ = delete_grant_item(&grant.account_id_hex).await;
    }
    Ok(())
}

pub async fn delete_grant(account_id_hex: &str) -> Result<u64, SecretStoreError> {
    let (generation, session_only) = {
        let _gate = grant_gate().lock().await;
        if account_id_hex.is_empty() {
            return Ok(GRANT_GENERATION.load(Ordering::SeqCst));
        }
        forget_grant_in_memory(account_id_hex)
    };
    if !session_only {
        let _ = delete_grant_item(account_id_hex).await;
    }
    Ok(generation)
}

pub async fn delete_grant_if_current(
    account_id_hex: &str,
    expected: u64,
) -> Result<u64, SecretStoreError> {
    let (generation, session_only) = {
        let _gate = grant_gate().lock().await;
        if account_id_hex.is_empty() || GRANT_GENERATION.load(Ordering::SeqCst) != expected {
            return Err(SecretStoreError::Superseded);
        }
        forget_grant_in_memory(account_id_hex)
    };
    if !session_only {
        let _ = delete_grant_item(account_id_hex).await;
    }
    Ok(generation)
}

pub async fn delete_seed(
    server_address: Option<&str>,
    account_id_hex: Option<&str>,
    epoch: u64,
) -> Result<(), SecretStoreError> {
    let _gate = seed_gate().lock().await;
    if seed_epoch_now() != epoch {
        return Ok(());
    }
    if let Some(account) = account_id_hex.filter(|account| !account.is_empty()) {
        let still_removed = {
            let _grant = grant_gate().lock().await;
            if seed_epoch_now() != epoch {
                return Ok(());
            }
            session_lock().grant_suppressed.contains(account)
        };
        if still_removed {
            let _ = delete_grant_item(account).await;
        }
    }
    if seed_epoch_now() != epoch {
        return Ok(());
    }
    let keyring = oo7::Keyring::new()
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    if seed_epoch_now() != epoch {
        return Ok(());
    }
    if let (Some(server), Some(account)) = (server_address, account_id_hex)
        && !server.is_empty()
        && !account.is_empty()
    {
        let attrs = scoped_seed_attributes(server, account);
        let _ = keyring.delete(&attrs).await;
        let _wrap_gate = wrap_gate().lock().await;
        session_lock().wrap_secrets.remove(server);
        let _ = keyring.delete(&wrap_secret_attributes(server)).await;
        let _ = keyring.delete(&pending_chain_attributes(server)).await;
        let _ = keyring.delete(&unsaved_recovery_attributes(server)).await;
    }
    if seed_epoch_now() != epoch {
        return Ok(());
    }
    delete_unscoped_seeds(&keyring).await
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct StoredHeaders {
    pub server: String,
    pub headers: Vec<CustomHeader>,
}

impl StoredHeaders {
    pub fn for_server(&self, server_address: &str) -> Vec<CustomHeader> {
        if self.server == server_address {
            self.headers.clone()
        } else {
            Vec::new()
        }
    }
}

pub fn cached_custom_headers() -> Option<StoredHeaders> {
    session_lock().headers.clone()
}

pub fn set_session_headers(
    server_address: &str,
    headers: &[CustomHeader],
) -> Result<u64, SecretStoreError> {
    validate_custom_headers(headers).map_err(SecretStoreError::InvalidHeader)?;
    let mut guard = session_lock();
    guard.headers_epoch = guard.headers_epoch.wrapping_add(1);
    guard.headers = Some(StoredHeaders {
        server: server_address.to_string(),
        headers: headers.to_vec(),
    });
    Ok(guard.headers_epoch)
}

pub fn begin_headers_removal() -> u64 {
    let mut guard = session_lock();
    guard.headers_epoch = guard.headers_epoch.wrapping_add(1);
    guard.headers = Some(StoredHeaders::default());
    guard.headers_epoch
}

pub async fn load_custom_headers_for(
    server_address: &str,
) -> Result<Vec<CustomHeader>, SecretStoreError> {
    Ok(load_custom_headers().await?.for_server(server_address))
}

pub async fn load_custom_headers() -> Result<StoredHeaders, SecretStoreError> {
    if let Some(cached) = cached_custom_headers() {
        return Ok(cached);
    }
    let _gate = headers_gate().lock().await;
    if let Some(cached) = cached_custom_headers() {
        return Ok(cached);
    }
    let epoch = headers_epoch_now();
    let keyring = oo7::Keyring::new()
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    let items = keyring
        .search_items(&headers_attributes())
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    let loaded = if let Some(item) = items.into_iter().next() {
        let secret = item
            .secret()
            .await
            .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
        match serde_json::from_slice::<StoredHeaders>(secret.as_bytes()) {
            Ok(stored) if validate_custom_headers(&stored.headers).is_ok() => stored,
            _ => return Err(SecretStoreError::UnreadableHeaders),
        }
    } else {
        StoredHeaders::default()
    };
    let mut guard = session_lock();
    if guard.headers_epoch == epoch {
        guard.headers = Some(loaded.clone());
        Ok(loaded)
    } else {
        Ok(guard.headers.clone().unwrap_or_default())
    }
}

pub async fn persist_custom_headers(
    stored: StoredHeaders,
    epoch: u64,
) -> Result<(), SecretStoreError> {
    validate_custom_headers(&stored.headers).map_err(SecretStoreError::InvalidHeader)?;
    let _gate = headers_gate().lock().await;
    if headers_epoch_now() != epoch {
        return Err(SecretStoreError::Superseded);
    }
    let keyring = oo7::Keyring::new()
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    if headers_epoch_now() != epoch {
        return Err(SecretStoreError::Superseded);
    }
    let attrs = headers_attributes();
    if stored.headers.is_empty() {
        return keyring
            .delete(&attrs)
            .await
            .map_err(|err| SecretStoreError::Backend(err.to_string()));
    }
    let bytes =
        serde_json::to_vec(&stored).map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    let written = keyring
        .create_item(HEADERS_LABEL, &attrs, bytes.as_slice(), true)
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()));
    if headers_epoch_now() != epoch {
        let _ = keyring.delete(&attrs).await;
        return Err(SecretStoreError::Superseded);
    }
    written
}

pub async fn delete_custom_headers(epoch: u64) -> Result<(), SecretStoreError> {
    let _gate = headers_gate().lock().await;
    if headers_epoch_now() != epoch {
        return Ok(());
    }
    let keyring = oo7::Keyring::new()
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    if headers_epoch_now() != epoch {
        return Ok(());
    }
    keyring
        .delete(&headers_attributes())
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))
}

fn forget_grant_in_memory(account_id_hex: &str) -> (u64, bool) {
    let generation = GRANT_GENERATION.fetch_add(1, Ordering::SeqCst) + 1;
    let mut guard = session_lock();
    let server = guard
        .grants
        .get(account_id_hex)
        .map(|grant| grant.server_address.clone());
    let session_only = server
        .as_deref()
        .is_some_and(|server| guard.session_only_servers.contains(server));
    guard.grants.remove(account_id_hex);
    guard.grant_suppressed.insert(account_id_hex.to_string());
    (generation, session_only)
}

fn session() -> &'static Mutex<SessionSecrets> {
    static STATE: OnceLock<Mutex<SessionSecrets>> = OnceLock::new();
    STATE.get_or_init(|| {
        Mutex::new(SessionSecrets {
            device_keys: HashMap::new(),
            grants: HashMap::new(),
            grant_suppressed: HashSet::new(),
            session_only_servers: HashSet::new(),
            session_seeds: HashMap::new(),
            wrap_secrets: HashMap::new(),
            seed_epoch: 0,
            headers: None,
            headers_epoch: 0,
        })
    })
}

fn session_lock() -> std::sync::MutexGuard<'static, SessionSecrets> {
    session().lock().unwrap_or_else(|err| err.into_inner())
}

fn device_gate() -> &'static tokio::sync::Mutex<()> {
    static GATE: OnceLock<tokio::sync::Mutex<()>> = OnceLock::new();
    GATE.get_or_init(|| tokio::sync::Mutex::new(()))
}

fn grant_gate() -> &'static tokio::sync::Mutex<()> {
    static GATE: OnceLock<tokio::sync::Mutex<()>> = OnceLock::new();
    GATE.get_or_init(|| tokio::sync::Mutex::new(()))
}

fn seed_gate() -> &'static tokio::sync::Mutex<()> {
    static GATE: OnceLock<tokio::sync::Mutex<()>> = OnceLock::new();
    GATE.get_or_init(|| tokio::sync::Mutex::new(()))
}

fn wrap_gate() -> &'static tokio::sync::Mutex<()> {
    static GATE: OnceLock<tokio::sync::Mutex<()>> = OnceLock::new();
    GATE.get_or_init(|| tokio::sync::Mutex::new(()))
}

fn headers_gate() -> &'static tokio::sync::Mutex<()> {
    static GATE: OnceLock<tokio::sync::Mutex<()>> = OnceLock::new();
    GATE.get_or_init(|| tokio::sync::Mutex::new(()))
}

fn headers_epoch_now() -> u64 {
    session_lock().headers_epoch
}

fn headers_attributes() -> HashMap<&'static str, &'static str> {
    HashMap::from([
        ("application", SECRET_APP_ATTR),
        ("kind", SECRET_KIND_HEADERS),
    ])
}

fn seed_key(server_address: &str, account_id_hex: &str) -> String {
    format!("{server_address}\n{account_id_hex}")
}

fn seed_epoch_now() -> u64 {
    session_lock().seed_epoch
}

fn forget_session_seed(key: &str) {
    session_lock().session_seeds.remove(key);
}

fn remembered_session_seed(server_address: &str, account_id_hex: &str) -> Option<Vec<u8>> {
    session_lock()
        .session_seeds
        .get(&seed_key(server_address, account_id_hex))
        .cloned()
}

fn cached_grant(account_id_hex: &str) -> Option<Option<StoredGrant>> {
    let guard = session_lock();
    if guard.grant_suppressed.contains(account_id_hex) {
        return Some(None);
    }
    guard.grants.get(account_id_hex).cloned().map(Some)
}

fn device_key_attributes(server_address: &str) -> HashMap<&'static str, &str> {
    HashMap::from([
        ("application", SECRET_APP_ATTR),
        ("kind", SECRET_KIND_DEVICE_KEY),
        ("server", server_address),
    ])
}

fn pending_chain_attributes(server_address: &str) -> HashMap<&'static str, &str> {
    HashMap::from([
        ("application", SECRET_APP_ATTR),
        ("kind", SECRET_KIND_PENDING_CHAIN),
        ("server", server_address),
    ])
}

fn unsaved_recovery_attributes(server_address: &str) -> HashMap<&'static str, &str> {
    HashMap::from([
        ("application", SECRET_APP_ATTR),
        ("kind", SECRET_KIND_UNSAVED_RECOVERY),
        ("server", server_address),
    ])
}

fn wrap_secret_attributes(server_address: &str) -> HashMap<&'static str, &str> {
    HashMap::from([
        ("application", SECRET_APP_ATTR),
        ("kind", SECRET_KIND_WRAP_SECRET),
        ("server", server_address),
    ])
}

fn grant_lookup_attributes(account_id_hex: &str) -> HashMap<&'static str, &str> {
    HashMap::from([
        ("application", SECRET_APP_ATTR),
        ("kind", SECRET_KIND_GRANT),
        ("account", account_id_hex),
    ])
}

fn grant_store_attributes<'a>(
    account_id_hex: &'a str,
    server_address: &'a str,
) -> HashMap<&'static str, &'a str> {
    HashMap::from([
        ("application", SECRET_APP_ATTR),
        ("kind", SECRET_KIND_GRANT),
        ("account", account_id_hex),
        ("server", server_address),
    ])
}

fn remember_device_key(server_address: &str, key: &DeviceSigningKey) {
    session_lock()
        .device_keys
        .insert(server_address.to_string(), key.clone());
}

async fn install_device_key(server_address: &str, persist: bool) -> DeviceSigningKey {
    let key = DeviceSigningKey::generate();
    remember_device_key(server_address, &key);
    if !persist || write_device_key(server_address, &key).await.is_err() {
        mark_session_only(server_address);
    }
    key
}

async fn delete_unscoped_seeds(keyring: &oo7::Keyring) -> Result<(), SecretStoreError> {
    let items = keyring
        .search_items(&unscoped_seed_attributes())
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    for item in items {
        let attrs = match item.attributes().await {
            Ok(attrs) => attrs,
            Err(_) => continue,
        };
        if attrs.contains_key("server") || attrs.contains_key("account") {
            continue;
        }
        let _ = item.delete().await;
    }
    Ok(())
}

async fn read_device_key(server_address: &str) -> Result<Option<DeviceSigningKey>, SecretStoreError> {
    let keyring = oo7::Keyring::new()
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    let attrs = device_key_attributes(server_address);
    let items = keyring
        .search_items(&attrs)
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    let Some(item) = items.into_iter().next() else {
        return Ok(None);
    };
    let secret = item
        .secret()
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    match DeviceSigningKey::from_bytes(secret.as_bytes()) {
        Ok(key) => Ok(Some(key)),
        Err(_) => {
            let _ = keyring.delete(&attrs).await;
            Ok(None)
        }
    }
}

async fn write_device_key(server_address: &str, key: &DeviceSigningKey) -> Result<(), SecretStoreError> {
    let keyring = oo7::Keyring::new()
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    let attrs = device_key_attributes(server_address);
    let bytes = key.to_bytes();
    keyring
        .create_item(DEVICE_KEY_LABEL, &attrs, bytes.as_slice(), true)
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))
}

async fn read_grant(account_id_hex: &str) -> Result<Option<StoredGrant>, SecretStoreError> {
    let keyring = oo7::Keyring::new()
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    let attrs = grant_lookup_attributes(account_id_hex);
    let items = keyring
        .search_items(&attrs)
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    let Some(item) = items.into_iter().next() else {
        return Ok(None);
    };
    let secret = item
        .secret()
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    match serde_json::from_slice::<StoredGrant>(secret.as_bytes()) {
        Ok(grant) if grant.account_id_hex == account_id_hex => Ok(Some(grant)),
        _ => {
            let _ = keyring.delete(&attrs).await;
            Ok(None)
        }
    }
}

async fn write_grant(grant: &StoredGrant) -> Result<(), SecretStoreError> {
    let keyring = oo7::Keyring::new()
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    let attrs = grant_store_attributes(&grant.account_id_hex, &grant.server_address);
    let bytes = serde_json::to_vec(grant).map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    keyring
        .create_item(GRANT_LABEL, &attrs, bytes.as_slice(), true)
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))
}

async fn delete_grant_item(account_id_hex: &str) -> Result<(), SecretStoreError> {
    let keyring = oo7::Keyring::new()
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))?;
    keyring
        .delete(&grant_lookup_attributes(account_id_hex))
        .await
        .map_err(|err| SecretStoreError::Backend(err.to_string()))
}

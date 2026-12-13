// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use crate::sync::crypto::{
    AccountKeys, CryptoError, DEVICE_LABEL_MAX_BYTES, DeviceSigningKey, FILE_CHUNK_SIZE, ID_SIZE, KEY_SIZE, TAG_SIZE,
    FileDescriptor, authority_proof, dpop_proof, normalize_server_address, seal_chunks_from,
};
use crate::sync::models::{
    ApproveDeviceBody, ChangePage, InboxPage, InboxTokenList, IssuedInboxToken, RecordIndexPage, RecoveryBody, RecoveryFetchBody,
    RemoteRecord, RotateBody, ServerDeviceList, ServerInfo, ServerRecoveryBlob, ServerSelfWrap,
    WrapKeyBody,
};
use crate::sync::private::{LocalEndpoint, PrivateRoute, SESSION_HEADER, SyncProvider};
use crate::sync::secret_store::{self, SecretStoreError, StoredGrant};
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use reqwest::header::{HeaderMap, HeaderName, HeaderValue};
use reqwest::{Client, ClientBuilder, Method, redirect::Policy};
use serde::Deserialize;
use serde::de::DeserializeOwned;
use tokio::io::{AsyncReadExt, AsyncSeekExt};
use std::collections::HashMap;
use std::fmt;
use std::io::SeekFrom;
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

static FLIGHT_IDS: AtomicU64 = AtomicU64::new(1);

const REQUEST_TIMEOUT_SECONDS: u64 = 45;
const CONNECT_TIMEOUT_SECONDS: u64 = 10;
/// A large file may take a long time on a slow link; the timeout of one transfer is much longer.
const FILE_TRANSFER_TIMEOUT_SECONDS: u64 = 30 * 60;
const FILE_BODY_PIECE: usize = 1 << 20;
const SEALED_CHUNK_BYTES: u64 = (FILE_CHUNK_SIZE + TAG_SIZE) as u64;
const SEALED_HEADER_BYTES: u64 = 1;
const UPLOAD_CHUNKS_PER_REQUEST: u64 = 3;
const UPLOAD_FAILURES_BEFORE_GIVING_UP: u32 = 3;
const UPLOAD_OFFSET_HEADER: &str = "Yank-Upload-Offset";
const REFRESH_WINDOW_SECONDS: u64 = 30;
const MAX_RETRY_AFTER_SECONDS: u64 = 60;
const MAX_EXPIRES_IN_SECONDS: i64 = 86_400;
const FORM_CONTENT_TYPE: &str = "application/x-www-form-urlencoded";
const DEVICE_NOT_APPROVED_CODE: &str = "device-not-approved";
const CONFLICT_STATUS: u16 = 409;
const PAYLOAD_TOO_LARGE_STATUS: u16 = 413;
const QUOTA_EXCEEDED_CODE: &str = "quota-exceeded";
/// What the person is told when the account is full on their server.
pub const OUT_OF_SPACE_MESSAGE: &str = "Your server is out of space.";
const RECOVERY_FLAG: &str = "1";
const AUTHORITY_GRANT: &str = "urn:yank:params:oauth:grant-type:authority";

#[derive(Debug, Clone)]
pub enum SyncApiError {
    InvalidAddress(CryptoError),
    Http(Arc<reqwest::Error>),
    Status {
        status: u16,
        code: String,
        conflict_record: Option<Box<RemoteRecord>>,
    },
    Decode(String),
    Unreachable,
    PrivateNetwork(&'static str),
    HeadersUnavailable(String),
    OidcRequired,
    AccountGone,
    Accepted(Box<SyncApiError>),
}

impl SyncApiError {
    fn is_retryable_upload_part(&self) -> bool {
        matches!(
            self,
            Self::Http(_) | Self::Unreachable | Self::Status { status: 408 | 429 | 500..=599, .. }
        )
    }

    pub fn is_record_write_refused(&self) -> bool {
        match self {
            Self::OidcRequired | Self::AccountGone => true,
            Self::Accepted(err) => err.is_record_write_refused(),
            Self::Status {
                status: 400 | 401 | 403 | 404 | 409 | 412 | 413 | 429,
                ..
            } => true,
            _ => false,
        }
    }

    pub fn is_fatal_sync(&self) -> bool {
        match self {
            Self::Http(_)
            | Self::Decode(_)
            | Self::Unreachable
            | Self::PrivateNetwork(_)
            | Self::HeadersUnavailable(_)
            | Self::OidcRequired
            | Self::AccountGone => true,
            Self::Accepted(err) => err.is_fatal_sync(),
            Self::Status { status: 403, .. } => true,
            Self::Status { status: 400, code, .. }
                if code == "invalid_grant"
                    || code == "invalid_dpop_proof"
                    || code == "use_dpop_nonce" =>
            {
                true
            }
            Self::Status {
                status: 401 | 429 | 500..=599,
                ..
            } => true,
            _ => false,
        }
    }

    pub fn stops_account(&self) -> bool {
        match self {
            Self::AccountGone => true,
            Self::Accepted(err) => err.stops_account(),
            _ => false,
        }
    }

    pub fn refuses_new_account(&self) -> bool {
        match self {
            Self::Status { status: 403, .. } => true,
            Self::Status { status: 400, code, .. } if code == "bad-request" => true,
            Self::Accepted(err) => err.refuses_new_account(),
            _ => false,
        }
    }

    pub fn requires_separate_sign_in(&self) -> bool {
        match self {
            Self::OidcRequired => true,
            Self::Accepted(err) => err.requires_separate_sign_in(),
            _ => false,
        }
    }

    pub fn is_account_gone(&self) -> bool {
        match self {
            Self::AccountGone => true,
            Self::Accepted(err) => err.is_account_gone(),
            _ => false,
        }
    }

    /// The account is full: the server refused a write with `quota-exceeded`, not one item that is too large.
    pub fn is_out_of_space(&self) -> bool {
        match self {
            Self::Status { status, code, .. } => {
                *status == PAYLOAD_TOO_LARGE_STATUS && code == QUOTA_EXCEEDED_CODE
            }
            Self::Accepted(err) => err.is_out_of_space(),
            _ => false,
        }
    }

    pub fn is_invalid_grant(&self) -> bool {
        match self {
            Self::Status { status: 400, code, .. } if code == "invalid_grant" => true,
            Self::Accepted(err) => err.is_invalid_grant(),
            _ => false,
        }
    }
}

impl fmt::Display for SyncApiError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidAddress(err) => write!(f, "{err}"),
            Self::Http(err) => write!(f, "network error: {}", err.as_ref()),
            Self::Status { status: 403, code, .. } if code == DEVICE_NOT_APPROVED_CODE => {
                f.write_str("This computer isn't approved yet. Approve it on a device you already use.")
            }
            Self::Status { status, code, .. }
                if *status == PAYLOAD_TOO_LARGE_STATUS && code == QUOTA_EXCEEDED_CODE =>
            {
                f.write_str(OUT_OF_SPACE_MESSAGE)
            }
            Self::Status { status, code, .. } => match key_change_message(*status, code) {
                Some(message) => f.write_str(message),
                None => write!(f, "server returned {status} ({code})"),
            },
            Self::Decode(msg) => write!(f, "invalid server response: {msg}"),
            Self::Unreachable => f.write_str("could not reach server"),
            Self::PrivateNetwork(message) => f.write_str(message),
            Self::HeadersUnavailable(msg) => write!(f, "{msg}"),
            Self::OidcRequired => f.write_str("This server requires a separate sign-in."),
            Self::AccountGone => f.write_str("This account is gone. Pair again to continue."),
            Self::Accepted(err) => write!(f, "{err}"),
        }
    }
}

impl std::error::Error for SyncApiError {}

/// What a person is told when the server refuses a change of the account key.
fn key_change_message(status: u16, code: &str) -> Option<&'static str> {
    if status != CONFLICT_STATUS {
        return None;
    }
    match code {
        "current-device" => Some("This device cannot remove itself."),
        "epoch-mismatch" => Some("The account key changed meanwhile. Wait for sync to finish and try again."),
        "devices-mismatch" => Some("A device joined or left meanwhile. Try again."),
        "recovery-required" => Some("This account needs a recovery key first."),
        "exists" => Some("This account already has a recovery key."),
        _ => None,
    }
}

impl From<reqwest::Error> for SyncApiError {
    fn from(value: reqwest::Error) -> Self {
        Self::Http(Arc::new(value.without_url()))
    }
}

#[derive(Debug, Deserialize)]
struct ErrorEnvelope {
    #[serde(default)]
    error: String,
    #[serde(default)]
    record: Option<RemoteRecord>,
}

#[derive(Debug, Deserialize)]
struct ChallengeBody {
    #[serde(rename = "challengeId")]
    challenge_id: String,
    #[serde(rename = "serverKey")]
    server_key: String,
}

#[derive(Debug, Deserialize)]
struct TokenBody {
    access_token: String,
    token_type: String,
    expires_in: i64,
    #[serde(default)]
    refresh_token: Option<String>,
    grant_id: String,
}

struct RawResponse {
    status: u16,
    body: Vec<u8>,
    content_type: Option<String>,
    dpop_nonce: Option<String>,
    retry_after: Option<String>,
}

struct PreparedGrant {
    grant: Option<StoredGrant>,
    generation: u64,
}

type SharedGrant = Arc<Result<StoredGrant, SyncApiError>>;

struct AccountFlight {
    id: u64,
    tx: tokio::sync::watch::Sender<Option<SharedGrant>>,
}

enum FlightJoin {
    Owner {
        id: u64,
        tx: tokio::sync::watch::Sender<Option<SharedGrant>>,
        rx: tokio::sync::watch::Receiver<Option<SharedGrant>>,
    },
    Waiter(tokio::sync::watch::Receiver<Option<SharedGrant>>),
}

enum GrantWork {
    Renew,
    SignIn,
    Recover,
}

struct FinishFlight {
    client: SyncClient,
    account: String,
    id: u64,
}

impl Drop for FinishFlight {
    fn drop(&mut self) {
        self.client.finish_flight(&self.account, self.id);
    }
}

struct ClientState {
    base_url: String,
    http: Client,
    provider: SyncProvider,
    private_route: Option<PrivateRoute>,
    nonce: Mutex<Option<String>>,
    flights: Mutex<HashMap<String, AccountFlight>>,
    device_key: Mutex<Option<DeviceSigningKey>>,
    device_name: Mutex<Option<String>>,
}

impl fmt::Debug for ClientState {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ClientState")
            .field("base_url", &self.base_url)
            .finish_non_exhaustive()
    }
}

#[derive(Debug, Clone)]
pub struct SyncClient {
    state: Arc<ClientState>,
}

impl SyncClient {
    pub fn new(
        server_address: &str,
        provider: SyncProvider,
        cloudflare_client_id: Option<String>,
    ) -> Result<Self, SyncApiError> {
        Self::configured(server_address, provider, false, cloudflare_client_id)
    }

    pub fn reconnect(server_address: &str, provider: SyncProvider) -> Result<Self, SyncApiError> {
        Self::configured(server_address, provider, true, None)
    }

    fn configured(
        server_address: &str,
        provider: SyncProvider,
        previously_validated: bool,
        cloudflare_client_id: Option<String>,
    ) -> Result<Self, SyncApiError> {
        let base_url =
            normalize_server_address(server_address).map_err(SyncApiError::InvalidAddress)?;
        let private_route =
            PrivateRoute::new(&base_url, provider, previously_validated, cloudflare_client_id)?;
        let http = Self::http_builder().build()?;
        Ok(Self {
            state: Arc::new(ClientState {
                base_url,
                http,
                provider,
                private_route,
                nonce: Mutex::new(None),
                flights: Mutex::new(HashMap::new()),
                device_key: Mutex::new(None),
                device_name: Mutex::new(None),
            }),
        })
    }

    fn http_builder() -> ClientBuilder {
        Client::builder()
            .redirect(Policy::none())
            .connect_timeout(Duration::from_secs(CONNECT_TIMEOUT_SECONDS))
            .timeout(Duration::from_secs(REQUEST_TIMEOUT_SECONDS))
    }

    pub fn provider(&self) -> SyncProvider {
        self.state.provider
    }

    pub async fn connect_from_form(&self) -> Result<(), SyncApiError> {
        if let Some(route) = &self.state.private_route {
            route.endpoint(true, Self::http_builder()).await?;
        }
        Ok(())
    }

    pub fn base_url(&self) -> &str {
        &self.state.base_url
    }

    pub fn remember_device_name(&self, name: &str) {
        *self
            .state
            .device_name
            .lock()
            .unwrap_or_else(|err| err.into_inner()) = Some(name.to_string());
    }

    pub async fn revoke_own_grant(&self, account_id_hex: &str) {
        let _ = tokio::time::timeout(
            Duration::from_secs(5),
            self.revoke_own_grant_once(account_id_hex),
        )
        .await;
    }

    async fn revoke_own_grant_once(&self, account_id_hex: &str) -> Result<(), SyncApiError> {
        let Some(grant) = self.usable_grant(account_id_hex).await? else {
            return Ok(());
        };
        let grant = if token_reusable(&grant, None, now_unix()) {
            grant
        } else {
            match self
                .refresh(
                    account_id_hex,
                    &grant,
                    secret_store::grant_generation(),
                )
                .await
            {
                Ok(saved) => saved,
                Err(_) => return Ok(()),
            }
        };
        let path = format!("/v1/grants/{}", grant.grant_id);
        let response = self
            .send_with_token(
                Method::DELETE,
                &path,
                None,
                &grant.access_token,
                Vec::new(),
                None,
            )
            .await?;
        let _ = response.status == 204 || response.status == 404;
        Ok(())
    }

    pub async fn get_info(&self) -> Result<ServerInfo, SyncApiError> {
        let raw = self
            .execute(Method::GET, "/v1/info", None, Vec::new(), None)
            .await?;
        parse_json(&raw)
    }

    pub async fn create_account(
        &self,
        keys: &AccountKeys,
        enrol_token: &str,
    ) -> Result<(), SyncApiError> {
        if !valid_enrol(enrol_token) {
            return Err(SyncApiError::Decode("invalid enrolment token".to_string()));
        }
        let generation = secret_store::grant_generation();
        let name = self.remembered_label()?;
        let account = keys.account_header();
        let authority = URL_SAFE_NO_PAD.encode(keys.authority_public_key());
        let body = form_body(&[
            ("account", account.as_str()),
            ("authority_key", authority.as_str()),
            ("name", name.as_str()),
        ]);
        let response = self
            .nonce_exchange(Method::POST, "/v1/accounts", &body, Some(enrol_token))
            .await?;
        if is_html_response(&response) {
            return Err(SyncApiError::Unreachable);
        }
        match response.status {
            201 => self
                .store_issued(&response.body, &account, &name, None, generation)
                .await
                .map(|_| ())
                .map_err(|err| SyncApiError::Accepted(Box::new(err))),
            200 => self
                .shared_grant(keys, generation, GrantWork::SignIn, None)
                .await
                .map(|_| ())
                .map_err(|err| SyncApiError::Accepted(Box::new(err))),
            _ => Err(error_from_raw(&response)),
        }
    }

    pub async fn sign_in(&self, keys: &AccountKeys) -> Result<(), SyncApiError> {
        let generation = secret_store::grant_generation();
        self.shared_grant(keys, generation, GrantWork::SignIn, None)
            .await
            .map(|_| ())
    }

    /// Signs in with the recovery proof. `keys` carries the recovery authority key in place of the account's own.
    pub async fn sign_in_with_recovery(&self, keys: &AccountKeys) -> Result<(), SyncApiError> {
        let generation = secret_store::grant_generation();
        self.shared_grant(keys, generation, GrantWork::Recover, None)
            .await
            .map(|_| ())
    }

    pub async fn get_record(
        &self,
        keys: &AccountKeys,
        collection: &str,
        id_hex: &str,
    ) -> Result<RemoteRecord, SyncApiError> {
        let raw = self
            .account_request(
                Method::GET,
                keys,
                &format!("/v1/records/{collection}/{id_hex}"),
                None,
                Vec::new(),
                None,
            )
            .await?;
        parse_json(&raw)
    }

    pub async fn put_record(
        &self,
        keys: &AccountKeys,
        collection: &str,
        id_hex: &str,
        write_salt: &[u8],
        ciphertext: Vec<u8>,
        based_on_position: Option<u64>,
    ) -> Result<u64, SyncApiError> {
        let mut headers = vec![
            ("Yank-Salt", URL_SAFE_NO_PAD.encode(write_salt)),
            ("Content-Type", "application/octet-stream".to_string()),
        ];
        match based_on_position {
            Some(pos) => headers.push(("If-Match", format!("\"{pos}\""))),
            None => headers.push(("If-None-Match", "*".to_string())),
        }
        let raw = self
            .account_request(
                Method::PUT,
                keys,
                &format!("/v1/records/{collection}/{id_hex}"),
                None,
                headers,
                Some(ciphertext),
            )
            .await?;
        #[derive(Deserialize)]
        struct PutResp {
            position: u64,
        }
        let parsed: PutResp = parse_json(&raw)?;
        Ok(parsed.position)
    }

    pub async fn get_changes(
        &self,
        keys: &AccountKeys,
        after: u64,
        wait_seconds: u64,
    ) -> Result<ChangePage, SyncApiError> {
        let query = format!("after={after}&wait={wait_seconds}");
        let raw = self
            .account_request(
                Method::GET,
                keys,
                "/v1/changes",
                Some(&query),
                Vec::new(),
                None,
            )
            .await?;
        parse_json(&raw)
    }

    pub async fn list_records(
        &self,
        keys: &AccountKeys,
        after: Option<&str>,
    ) -> Result<RecordIndexPage, SyncApiError> {
        let query = match after {
            Some(cursor) if !cursor.is_empty() => Some(format!("after={cursor}")),
            _ => None,
        };
        let raw = self
            .account_request(
                Method::GET,
                keys,
                "/v1/records",
                query.as_deref(),
                Vec::new(),
                None,
            )
            .await?;
        parse_json(&raw)
    }

    pub async fn list_devices(&self, keys: &AccountKeys) -> Result<ServerDeviceList, SyncApiError> {
        let raw = self
            .account_request(Method::GET, keys, "/v1/devices", None, Vec::new(), None)
            .await?;
        parse_json(&raw)
    }

    /// Registers this device's wrap key, so a later key change can be sealed to it.
    pub async fn set_wrap_key(
        &self,
        keys: &AccountKeys,
        body: &WrapKeyBody,
    ) -> Result<(), SyncApiError> {
        self.send_json(Method::POST, keys, "/v1/devices/wrap-key", body).await
    }

    /// Approves a device that has just paired, with the wrap key and mac that the hello carried.
    pub async fn approve_device(
        &self,
        keys: &AccountKeys,
        body: &ApproveDeviceBody,
    ) -> Result<(), SyncApiError> {
        self.send_json(Method::POST, keys, "/v1/devices/approve", body).await
    }

    /// Stores the first recovery data of an account that has none. The account is gated from then on.
    pub async fn set_recovery(&self, keys: &AccountKeys, body: &RecoveryBody) -> Result<(), SyncApiError> {
        self.send_json(Method::POST, keys, "/v1/recovery", body).await
    }

    /// Replaces the recovery data of an account that has some, so the old recovery key stops working.
    pub async fn replace_recovery(&self, keys: &AccountKeys, body: &RecoveryBody) -> Result<(), SyncApiError> {
        self.send_json(Method::POST, keys, "/v1/recovery/replace", body).await
    }

    /// Switches the account to its next key in one step. A refused request changes nothing.
    pub async fn rotate_account(&self, keys: &AccountKeys, body: &RotateBody) -> Result<(), SyncApiError> {
        self.send_json(Method::POST, keys, "/v1/account/rotate", body).await
    }

    /// The key chain sealed under a recovery handle, or None when the server knows no such handle. Needs no sign-in.
    pub async fn fetch_recovery_blob(&self, handle: &str) -> Result<Option<ServerRecoveryBlob>, SyncApiError> {
        let body = serde_json::to_vec(&RecoveryFetchBody {
            handle: handle.to_string(),
        })
        .map_err(|err| SyncApiError::Decode(err.to_string()))?;
        let raw = self
            .execute(
                Method::POST,
                "/v1/recovery/fetch",
                None,
                vec![("Content-Type", "application/json".to_string())],
                Some(body),
            )
            .await?;
        if raw.status == 404 && !is_html_response(&raw) {
            return Ok(None);
        }
        parse_json(&raw).map(Some)
    }

    /// The new key chain a rotation sealed for this device, or None when none is waiting.
    pub async fn fetch_self_wrap(&self, keys: &AccountKeys) -> Result<Option<ServerSelfWrap>, SyncApiError> {
        let raw = self
            .account_request(Method::GET, keys, "/v1/devices/self/wrap", None, Vec::new(), None)
            .await?;
        if raw.status == 404 && !is_html_response(&raw) {
            return Ok(None);
        }
        parse_json(&raw).map(Some)
    }

    pub async fn acknowledge_self_wrap(&self, keys: &AccountKeys) -> Result<(), SyncApiError> {
        let raw = self
            .account_request(Method::DELETE, keys, "/v1/devices/self/wrap", None, Vec::new(), None)
            .await?;
        ensure_success(&raw)
    }

    async fn send_json(
        &self,
        method: Method,
        keys: &AccountKeys,
        path: &str,
        payload: &impl serde::Serialize,
    ) -> Result<(), SyncApiError> {
        let body = serde_json::to_vec(payload).map_err(|err| SyncApiError::Decode(err.to_string()))?;
        let raw = self
            .account_request(
                method,
                keys,
                path,
                None,
                vec![("Content-Type", "application/json".to_string())],
                Some(body),
            )
            .await?;
        ensure_success(&raw)
    }

    pub async fn put_file(
        &self,
        keys: &AccountKeys,
        file_id_hex: &str,
        stored_bytes: Vec<u8>,
    ) -> Result<(), SyncApiError> {
        let raw = self
            .account_request(
                Method::PUT,
                keys,
                &format!("/v1/files/{file_id_hex}"),
                None,
                vec![("Content-Type", "application/octet-stream".to_string())],
                Some(stored_bytes),
            )
            .await?;
        ensure_success(&raw)
    }

    /// Uploads a sealed file from disk, read in pieces. An answer of 200 means the server held the same bytes.
    pub async fn put_file_from(
        &self,
        keys: &AccountKeys,
        file_id_hex: &str,
        sealed: &Path,
        length: u64,
    ) -> Result<(), SyncApiError> {
        self.file_request(
            Method::PUT,
            keys,
            &format!("/v1/files/{file_id_hex}"),
            vec![("Content-Type", "application/octet-stream".to_string())],
            Some(FileBody::Range {
                path: sealed,
                start: 0,
                length,
            }),
        )
        .await
        .map(drop)
    }

    /// Sends a sealed file. A server that takes resumable uploads gets it in parts of whole sealed chunks and, after
    /// a failure, is asked how much it holds before the rest goes; an older server gets it in one request.
    pub async fn upload_file(
        &self,
        keys: &AccountKeys,
        file_id_hex: &str,
        sealed: SealedSource<'_>,
        length: u64,
        resumable: bool,
    ) -> Result<(), SyncApiError> {
        if !resumable {
            return match sealed {
                SealedSource::Memory(bytes) => self.put_file(keys, file_id_hex, bytes.to_vec()).await,
                SealedSource::Disk(path) => self.put_file_from(keys, file_id_hex, path, length).await,
                SealedSource::Resealed { .. } => Err(SyncApiError::Decode(
                    "a file is sent whole from a sealed file or from memory".to_string(),
                )),
            };
        }
        let route = format!("/v1/files/{file_id_hex}/upload");
        let mut state = self.begin_upload(keys, &route, length).await?;
        let mut failures = 0;
        while !state.done {
            if !is_sealed_boundary(state.offset, length) {
                return Err(SyncApiError::Decode("the server holds a part of a file that does not fit it".to_string()));
            }
            let end = next_upload_end(state.offset, length);
            match self.send_upload_part(keys, &route, &sealed, state.offset, end - state.offset).await {
                Ok(next) => {
                    failures = 0;
                    state = next;
                }
                Err(err) => {
                    failures += 1;
                    if !err.is_retryable_upload_part() || failures >= UPLOAD_FAILURES_BEFORE_GIVING_UP {
                        return Err(err);
                    }
                    state = self.begin_upload(keys, &route, length).await?;
                }
            }
        }
        Ok(())
    }

    async fn begin_upload(&self, keys: &AccountKeys, route: &str, length: u64) -> Result<UploadState, SyncApiError> {
        let body = serde_json::to_vec(&serde_json::json!({ "length": length }))
            .map_err(|err| SyncApiError::Decode(err.to_string()))?;
        let response = self
            .file_request(
                Method::POST,
                keys,
                route,
                vec![("Content-Type", "application/json".to_string())],
                Some(FileBody::Bytes(&body)),
            )
            .await?;
        upload_state(response).await
    }

    async fn send_upload_part(
        &self,
        keys: &AccountKeys,
        route: &str,
        sealed: &SealedSource<'_>,
        offset: u64,
        length: u64,
    ) -> Result<UploadState, SyncApiError> {
        let headers = vec![
            ("Content-Type", "application/octet-stream".to_string()),
            (UPLOAD_OFFSET_HEADER, offset.to_string()),
        ];
        let response = self
            .file_request(Method::PATCH, keys, route, headers, Some(sealed.part(offset, length)?))
            .await?;
        upload_state(response).await
    }

    /// A sealed file from byte `from` on, to be read as a stream. The answer is 206 when the server honoured
    /// the range and 200 when it sent the whole file.
    pub async fn get_file_from(
        &self,
        keys: &AccountKeys,
        file_id_hex: &str,
        from: u64,
    ) -> Result<reqwest::Response, SyncApiError> {
        let headers = if from == 0 {
            Vec::new()
        } else {
            vec![("Range", format!("bytes={from}-"))]
        };
        self.file_request(Method::GET, keys, &format!("/v1/files/{file_id_hex}"), headers, None)
            .await
    }

    pub async fn get_file(
        &self,
        keys: &AccountKeys,
        file_id_hex: &str,
    ) -> Result<Vec<u8>, SyncApiError> {
        let raw = self
            .account_request(
                Method::GET,
                keys,
                &format!("/v1/files/{file_id_hex}"),
                None,
                Vec::new(),
                None,
            )
            .await?;
        ensure_success(&raw)?;
        Ok(raw.body)
    }

    pub async fn delete_file(
        &self,
        keys: &AccountKeys,
        file_id_hex: &str,
    ) -> Result<(), SyncApiError> {
        let raw = self
            .account_request(
                Method::DELETE,
                keys,
                &format!("/v1/files/{file_id_hex}"),
                None,
                Vec::new(),
                None,
            )
            .await?;
        if raw.status == 404 && !is_html_response(&raw) {
            return Ok(());
        }
        ensure_success(&raw)
    }

    pub async fn delete_upload(&self, keys: &AccountKeys, file_id_hex: &str) -> Result<(), SyncApiError> {
        let raw = self
            .account_request(
                Method::DELETE,
                keys,
                &format!("/v1/files/{file_id_hex}/upload"),
                None,
                Vec::new(),
                None,
            )
            .await?;
        if raw.status == 404 && !is_html_response(&raw) {
            return Ok(());
        }
        ensure_success(&raw)
    }

    pub async fn put_inbox_key(
        &self,
        keys: &AccountKeys,
        record: &[u8],
    ) -> Result<(), SyncApiError> {
        let payload = serde_json::json!({ "record": URL_SAFE_NO_PAD.encode(record) });
        let body = serde_json::to_vec(&payload)
            .map_err(|err| SyncApiError::Decode(err.to_string()))?;
        let raw = self
            .account_request(
                Method::PUT,
                keys,
                "/v1/inbox/key",
                None,
                vec![("Content-Type", "application/json".to_string())],
                Some(body),
            )
            .await?;
        ensure_success(&raw)
    }

    pub async fn list_inbox(
        &self,
        keys: &AccountKeys,
        after: Option<&str>,
    ) -> Result<InboxPage, SyncApiError> {
        let query = match after {
            Some(cursor) if !cursor.is_empty() => Some(format!("after={cursor}")),
            _ => None,
        };
        let raw = self
            .account_request(Method::GET, keys, "/v1/inbox", query.as_deref(), Vec::new(), None)
            .await?;
        parse_json(&raw)
    }

    pub async fn list_inbox_tokens(&self, keys: &AccountKeys) -> Result<InboxTokenList, SyncApiError> {
        let raw = self
            .account_request(Method::GET, keys, "/v1/inbox/tokens", None, Vec::new(), None)
            .await?;
        parse_json(&raw)
    }

    pub async fn create_inbox_token(
        &self,
        keys: &AccountKeys,
        name: &str,
        kind: &str,
    ) -> Result<IssuedInboxToken, SyncApiError> {
        let body = serde_json::to_vec(&serde_json::json!({ "name": name, "kind": kind }))
            .map_err(|err| SyncApiError::Decode(err.to_string()))?;
        let raw = self
            .account_request(
                Method::POST,
                keys,
                "/v1/inbox/tokens",
                None,
                vec![("Content-Type", "application/json".to_string())],
                Some(body),
            )
            .await?;
        let issued: IssuedInboxToken = parse_json(&raw)?;
        if issued.id.is_empty() || issued.token.is_empty() {
            return Err(SyncApiError::Decode("The new token was missing a field.".to_string()));
        }
        Ok(issued)
    }

    /// Asks the relay, through the server, to show a sealed alert on one phone.
    pub async fn push_notice(&self, keys: &AccountKeys, handle: &str, payload: &[u8]) -> Result<(), SyncApiError> {
        let body = serde_json::to_vec(&serde_json::json!({
            "handle": handle,
            "kind": "notice",
            "payload": URL_SAFE_NO_PAD.encode(payload),
        }))
        .map_err(|err| SyncApiError::Decode(err.to_string()))?;
        let raw = self
            .account_request(
                Method::POST,
                keys,
                "/v1/push",
                None,
                vec![("Content-Type", "application/json".to_string())],
                Some(body),
            )
            .await?;
        ensure_success(&raw)
    }

    pub async fn delete_inbox_token(&self, keys: &AccountKeys, id: &str) -> Result<(), SyncApiError> {
        let raw = self
            .account_request(
                Method::DELETE,
                keys,
                &format!("/v1/inbox/tokens/{id}"),
                None,
                Vec::new(),
                None,
            )
            .await?;
        if raw.status == 404 && !is_html_response(&raw) {
            return Ok(());
        }
        ensure_success(&raw)
    }

    pub async fn delete_inbox_item(
        &self,
        keys: &AccountKeys,
        id_hex: &str,
    ) -> Result<(), SyncApiError> {
        let raw = self
            .account_request(
                Method::DELETE,
                keys,
                &format!("/v1/inbox/{id_hex}"),
                None,
                Vec::new(),
                None,
            )
            .await?;
        if raw.status == 404 && !is_html_response(&raw) {
            return Ok(());
        }
        ensure_success(&raw)
    }

    pub async fn create_share(
        &self,
        keys: &AccountKeys,
        id_hex: &str,
        ciphertext: &[u8],
        expires_at: i64,
        one_view: bool,
    ) -> Result<String, SyncApiError> {
        let payload = serde_json::json!({
            "id": id_hex,
            "ciphertext": URL_SAFE_NO_PAD.encode(ciphertext),
            "expiresAt": expires_at,
            "oneView": one_view,
        });
        let body = serde_json::to_vec(&payload)
            .map_err(|err| SyncApiError::Decode(err.to_string()))?;
        let raw = self
            .account_request(
                Method::POST,
                keys,
                "/v1/shares",
                None,
                vec![("Content-Type", "application/json".to_string())],
                Some(body),
            )
            .await?;
        #[derive(Deserialize)]
        struct Resp {
            id: String,
        }
        let parsed: Resp = parse_json(&raw)?;
        Ok(parsed.id)
    }

    pub async fn post_pairing_request(
        &self,
        pairing_id_hex: &str,
        message: &[u8],
    ) -> Result<(), SyncApiError> {
        let payload = serde_json::json!({
            "id": pairing_id_hex,
            "message": URL_SAFE_NO_PAD.encode(message),
        });
        let body = serde_json::to_vec(&payload)
            .map_err(|err| SyncApiError::Decode(err.to_string()))?;
        let raw = self
            .execute(
                Method::POST,
                "/v1/pairing/request",
                None,
                vec![("Content-Type", "application/json".to_string())],
                Some(body),
            )
            .await?;
        ensure_success(&raw)
    }

    pub async fn post_pairing_response(
        &self,
        pairing_id_hex: &str,
        message: &[u8],
    ) -> Result<(), SyncApiError> {
        let payload = serde_json::json!({
            "id": pairing_id_hex,
            "message": URL_SAFE_NO_PAD.encode(message),
        });
        let body = serde_json::to_vec(&payload)
            .map_err(|err| SyncApiError::Decode(err.to_string()))?;
        let raw = self
            .execute(
                Method::POST,
                "/v1/pairing/response",
                None,
                vec![("Content-Type", "application/json".to_string())],
                Some(body),
            )
            .await?;
        ensure_success(&raw)
    }

    pub async fn fetch_pairing_messages(
        &self,
        pairing_id_hex: &str,
        kind: &str,
    ) -> Result<Vec<String>, SyncApiError> {
        let payload = serde_json::json!({
            "id": pairing_id_hex,
            "kind": kind,
        });
        let body = serde_json::to_vec(&payload)
            .map_err(|err| SyncApiError::Decode(err.to_string()))?;
        let raw = self
            .execute(
                Method::POST,
                "/v1/pairing/fetch",
                None,
                vec![("Content-Type", "application/json".to_string())],
                Some(body),
            )
            .await?;
        #[derive(Deserialize)]
        struct Resp {
            messages: Vec<String>,
        }
        let parsed: Resp = parse_json(&raw)?;
        Ok(parsed.messages)
    }

    async fn account_request(
        &self,
        method: Method,
        keys: &AccountKeys,
        path: &str,
        query: Option<&str>,
        headers: Vec<(&'static str, String)>,
        body: Option<Vec<u8>>,
    ) -> Result<RawResponse, SyncApiError> {
        require_path(path)?;
        let token = self.token_for(keys, None).await?;
        let response = self
            .send_with_token(method.clone(), path, query, &token, headers.clone(), body.clone())
            .await?;
        if response.status != 401 {
            return Ok(response);
        }
        let err = error_from_raw(&response);
        if matches!(err, SyncApiError::OidcRequired | SyncApiError::Unreachable)
            || is_invalid_dpop(&err)
        {
            return Err(err);
        }
        let next = self.token_for(keys, Some(token.as_str())).await?;
        if next == token {
            return Err(err);
        }
        self.send_with_token(method, path, query, &next, headers, body)
            .await
    }

    async fn send_with_token(
        &self,
        method: Method,
        path: &str,
        query: Option<&str>,
        token: &str,
        mut headers: Vec<(&'static str, String)>,
        body: Option<Vec<u8>>,
    ) -> Result<RawResponse, SyncApiError> {
        let proof = self.dpop(method.as_str(), path, Some(token), None).await?;
        headers.push(("Authorization", format!("DPoP {token}")));
        headers.push(("DPoP", proof));
        self.execute(method, path, query, headers, body).await
    }

    async fn token_for(
        &self,
        keys: &AccountKeys,
        rejected: Option<&str>,
    ) -> Result<String, SyncApiError> {
        if let Some(token) = self.reusable_token(keys, rejected).await? {
            return Ok(token);
        }
        let generation = secret_store::grant_generation();
        self.shared_grant(
            keys,
            generation,
            GrantWork::Renew,
            rejected.map(str::to_string),
        )
        .await
        .map(|grant| grant.access_token)
    }

    async fn shared_grant(
        &self,
        keys: &AccountKeys,
        generation: u64,
        work: GrantWork,
        rejected: Option<String>,
    ) -> Result<StoredGrant, SyncApiError> {
        let account = keys.account_header();
        match self.join_account_flight(&account) {
            FlightJoin::Waiter(rx) => await_shared_grant(rx).await,
            FlightJoin::Owner { id, tx, rx } => {
                let client = self.clone();
                let keys = keys.clone();
                let account_key = account.clone();
                tokio::spawn(async move {
                    let _finish = FinishFlight {
                        client: client.clone(),
                        account: account_key,
                        id,
                    };
                    let outcome = client
                        .run_grant_work(&keys, generation, work, rejected.as_deref())
                        .await;
                    let _ = tx.send_replace(Some(Arc::new(outcome)));
                });
                await_shared_grant(rx).await
            }
        }
    }

    async fn run_grant_work(
        &self,
        keys: &AccountKeys,
        generation: u64,
        work: GrantWork,
        rejected: Option<&str>,
    ) -> Result<StoredGrant, SyncApiError> {
        match work {
            GrantWork::Renew => self.run_renewal(keys, generation, rejected).await,
            GrantWork::SignIn => {
                let name = self.remembered_label()?;
                self.sign_in_replacing(keys, &name, false, generation).await
            }
            GrantWork::Recover => {
                let name = self.remembered_label()?;
                self.sign_in_once(keys, &name, generation, true).await
            }
        }
    }

    async fn run_renewal(
        &self,
        keys: &AccountKeys,
        generation: u64,
        rejected: Option<&str>,
    ) -> Result<StoredGrant, SyncApiError> {
        if let Some(grant) = self.matching_grant(keys).await?
            && token_reusable(&grant, rejected, now_unix())
        {
            return Ok(grant);
        }
        let prepared = self.prepare_grant(keys, generation).await?;
        if let Some(grant) = &prepared.grant
            && token_reusable(grant, rejected, now_unix())
        {
            return Ok(grant.clone());
        }
        self.renew_prepared(keys, prepared).await
    }

    fn join_account_flight(&self, account: &str) -> FlightJoin {
        let mut guard = self
            .state
            .flights
            .lock()
            .unwrap_or_else(|err| err.into_inner());
        if let Some(flight) = guard.get(account) {
            return FlightJoin::Waiter(flight.tx.subscribe());
        }
        let (tx, rx) = tokio::sync::watch::channel(None);
        let id = FLIGHT_IDS.fetch_add(1, Ordering::SeqCst);
        guard.insert(
            account.to_string(),
            AccountFlight { id, tx: tx.clone() },
        );
        FlightJoin::Owner { id, tx, rx }
    }

    fn finish_flight(&self, account: &str, id: u64) {
        let mut guard = self
            .state
            .flights
            .lock()
            .unwrap_or_else(|err| err.into_inner());
        if guard.get(account).is_some_and(|flight| flight.id == id) {
            guard.remove(account);
        }
    }

    async fn reusable_token(
        &self,
        keys: &AccountKeys,
        rejected: Option<&str>,
    ) -> Result<Option<String>, SyncApiError> {
        let Some(grant) = self.matching_grant(keys).await? else {
            return Ok(None);
        };
        if token_reusable(&grant, rejected, now_unix()) {
            Ok(Some(grant.access_token))
        } else {
            Ok(None)
        }
    }

    async fn matching_grant(&self, keys: &AccountKeys) -> Result<Option<StoredGrant>, SyncApiError> {
        self.usable_grant(&keys.account_header()).await
    }

    async fn usable_grant(&self, account_id_hex: &str) -> Result<Option<StoredGrant>, SyncApiError> {
        let Some(grant) = secret_store::load_grant(account_id_hex)
            .await
            .map_err(store_err)?
        else {
            return Ok(None);
        };
        let thumb = self.thumbprint_hex().await?;
        if grant_usable(&grant, account_id_hex, &self.state.base_url, &thumb) {
            Ok(Some(grant))
        } else {
            Ok(None)
        }
    }

    async fn prepare_grant(
        &self,
        keys: &AccountKeys,
        generation_at_start: u64,
    ) -> Result<PreparedGrant, SyncApiError> {
        let account = keys.account_header();
        let Some(grant) = secret_store::load_grant(&account).await.map_err(store_err)? else {
            return Ok(PreparedGrant {
                grant: None,
                generation: generation_at_start,
            });
        };
        let thumb = self.thumbprint_hex().await?;
        if grant_usable(&grant, &account, &self.state.base_url, &thumb) {
            return Ok(PreparedGrant {
                grant: Some(grant),
                generation: generation_at_start,
            });
        }
        let generation = match secret_store::delete_grant_if_current(&account, generation_at_start)
            .await
        {
            Ok(generation) => generation,
            Err(SecretStoreError::Superseded) => {
                return Err(SyncApiError::Decode("token renewal ended".to_string()));
            }
            Err(err) => return Err(store_err(err)),
        };
        Ok(PreparedGrant {
            grant: None,
            generation,
        })
    }

    async fn renew_prepared(
        &self,
        keys: &AccountKeys,
        prepared: PreparedGrant,
    ) -> Result<StoredGrant, SyncApiError> {
        if let Some(grant) = prepared.grant {
            match self
                .refresh(&keys.account_header(), &grant, prepared.generation)
                .await
            {
                Ok(saved) => return Ok(saved),
                Err(err) if err.is_invalid_grant() => {
                    let generation = match secret_store::delete_grant_if_current(
                        &keys.account_header(),
                        prepared.generation,
                    )
                    .await
                    {
                        Ok(generation) => generation,
                        Err(SecretStoreError::Superseded) => {
                            return Err(SyncApiError::Decode("token renewal ended".to_string()));
                        }
                        Err(err) => return Err(store_err(err)),
                    };
                    let name = if grant.device_name.is_empty() {
                        self.remembered_label()?
                    } else {
                        grant.device_name
                    };
                    return self
                        .sign_in_replacing(keys, &name, true, generation)
                        .await;
                }
                Err(err) => return Err(err),
            }
        }
        let name = self.remembered_label()?;
        self.sign_in_replacing(keys, &name, true, prepared.generation)
            .await
    }

    async fn refresh(
        &self,
        account_id_hex: &str,
        grant: &StoredGrant,
        generation: u64,
    ) -> Result<StoredGrant, SyncApiError> {
        let body = form_body(&[
            ("grant_type", "refresh_token"),
            ("refresh_token", grant.refresh_token.as_str()),
        ]);
        let response = self
            .nonce_exchange(Method::POST, "/v1/oauth/token", &body, None)
            .await?;
        if response.status != 200 {
            return Err(error_from_raw(&response));
        }
        if is_html_response(&response) {
            return Err(SyncApiError::Unreachable);
        }
        self.store_issued(
            &response.body,
            account_id_hex,
            &grant.device_name,
            Some(grant.refresh_token.as_str()),
            generation,
        )
        .await
    }

    async fn sign_in_replacing(
        &self,
        keys: &AccountKeys,
        name: &str,
        account_gone: bool,
        generation: u64,
    ) -> Result<StoredGrant, SyncApiError> {
        let label = device_label(name);
        match self.sign_in_once(keys, &label, generation, false).await {
            Ok(grant) => Ok(grant),
            Err(err) if !err.is_invalid_grant() => Err(err),
            Err(_) => match self.sign_in_once(keys, &label, generation, false).await {
                Ok(grant) => Ok(grant),
                Err(err) if account_gone && err.is_invalid_grant() => Err(SyncApiError::AccountGone),
                Err(err) => Err(err),
            },
        }
    }

    /// Signs in once. With `recovery`, `keys.authority_key` is the recovery authority key and the server admits
    /// this device's key at once.
    async fn sign_in_once(
        &self,
        keys: &AccountKeys,
        name: &str,
        generation: u64,
        recovery: bool,
    ) -> Result<StoredGrant, SyncApiError> {
        let account = keys.account_header();
        let challenge_body = form_body(&[("account", account.as_str())]);
        let challenge = self
            .nonce_exchange(Method::POST, "/v1/oauth/challenge", &challenge_body, None)
            .await?;
        if challenge.status != 200 {
            return Err(error_from_raw(&challenge));
        }
        if is_html_response(&challenge) {
            return Err(SyncApiError::Unreachable);
        }
        let parsed: ChallengeBody = serde_json::from_slice(&challenge.body)
            .map_err(|_| SyncApiError::Decode("invalid challenge".to_string()))?;
        let challenge_id: [u8; ID_SIZE] = decode_fixed(&parsed.challenge_id, ID_SIZE)
            .ok_or_else(|| SyncApiError::Decode("invalid challenge".to_string()))?;
        let server_key: [u8; KEY_SIZE] = decode_fixed(&parsed.server_key, KEY_SIZE)
            .ok_or_else(|| SyncApiError::Decode("invalid challenge".to_string()))?;
        let device = self.device_key().await?;
        let jkt = device.thumbprint().map_err(crypto_err)?;
        let proof = authority_proof(
            &keys.authority_key,
            &server_key,
            &keys.account_id,
            &challenge_id,
            &jkt,
            self.state.base_url.as_bytes(),
        )
        .map_err(crypto_err)?;
        let proof_text = URL_SAFE_NO_PAD.encode(proof);
        let mut fields = vec![
            ("grant_type", AUTHORITY_GRANT),
            ("challenge_id", parsed.challenge_id.as_str()),
            ("proof", proof_text.as_str()),
            ("name", name),
            ("kind", "app"),
        ];
        if recovery {
            fields.push(("recovery", RECOVERY_FLAG));
        }
        let token_body = form_body(&fields);
        let token = self
            .nonce_exchange(Method::POST, "/v1/oauth/token", &token_body, None)
            .await?;
        if token.status != 200 {
            return Err(error_from_raw(&token));
        }
        if is_html_response(&token) {
            return Err(SyncApiError::Unreachable);
        }
        self.store_issued(&token.body, &account, name, None, generation)
            .await
    }

    async fn store_issued(
        &self,
        body: &[u8],
        account_id_hex: &str,
        name: &str,
        existing_refresh: Option<&str>,
        generation: u64,
    ) -> Result<StoredGrant, SyncApiError> {
        let parsed: TokenBody = serde_json::from_slice(body)
            .map_err(|_| SyncApiError::Decode("invalid token response".to_string()))?;
        if parsed.token_type != "DPoP" || !(1..=MAX_EXPIRES_IN_SECONDS).contains(&parsed.expires_in)
        {
            return Err(SyncApiError::Decode("invalid token response".to_string()));
        }
        if canonical_fixed(&parsed.access_token, KEY_SIZE).is_none()
            || !is_lower_hex(&parsed.grant_id, ID_SIZE * 2)
            || !is_lower_hex(account_id_hex, ID_SIZE * 2)
        {
            return Err(SyncApiError::Decode("invalid token response".to_string()));
        }
        let refresh = match parsed.refresh_token.as_deref().or(existing_refresh) {
            Some(value) if canonical_fixed(value, KEY_SIZE).is_some() => value.to_string(),
            _ => return Err(SyncApiError::Decode("invalid token response".to_string())),
        };
        let expires_at = now_unix().checked_add(parsed.expires_in as u64).ok_or_else(|| {
            SyncApiError::Decode("invalid token response".to_string())
        })?;
        let grant = StoredGrant {
            account_id_hex: account_id_hex.to_string(),
            access_token: parsed.access_token,
            expires_at,
            refresh_token: refresh,
            grant_id: parsed.grant_id,
            device_name: device_label(name),
            server_address: self.state.base_url.clone(),
            key_thumbprint_hex: self.thumbprint_hex().await?,
        };
        secret_store::save_grant(&grant, generation)
            .await
            .map_err(store_err)?;
        Ok(grant)
    }

    async fn nonce_exchange(
        &self,
        method: Method,
        path: &str,
        body: &str,
        enrol: Option<&str>,
    ) -> Result<RawResponse, SyncApiError> {
        let first = self
            .post_nonce_once(method.clone(), path, body, enrol)
            .await?;
        let first = if is_use_nonce(&first) {
            self.post_nonce_once(method.clone(), path, body, enrol)
                .await?
        } else {
            first
        };
        if first.status != 429 {
            return Ok(first);
        }
        let Some(delay) = retry_after_delay(first.retry_after.as_deref()) else {
            return Ok(first);
        };
        tokio::time::sleep(delay).await;
        let second = self.post_nonce_once(method.clone(), path, body, enrol).await?;
        if is_use_nonce(&second) {
            return self.post_nonce_once(method, path, body, enrol).await;
        }
        Ok(second)
    }

    async fn post_nonce_once(
        &self,
        method: Method,
        path: &str,
        body: &str,
        enrol: Option<&str>,
    ) -> Result<RawResponse, SyncApiError> {
        require_path(path)?;
        let nonce = self.current_nonce();
        let proof = self
            .dpop(method.as_str(), path, None, nonce.as_deref())
            .await?;
        let mut headers = vec![
            ("DPoP", proof),
            ("Content-Type", FORM_CONTENT_TYPE.to_string()),
        ];
        if let Some(token) = enrol {
            headers.push(("Yank-Enrol", token.to_string()));
        }
        let response = self
            .execute(method, path, None, headers, Some(body.as_bytes().to_vec()))
            .await?;
        self.remember_nonce(response.dpop_nonce.as_deref());
        Ok(response)
    }

    async fn dpop(
        &self,
        method: &str,
        path: &str,
        access_token: Option<&str>,
        nonce: Option<&str>,
    ) -> Result<String, SyncApiError> {
        let key = self.device_key().await?;
        let htu = format!("{}{path}", self.state.base_url);
        dpop_proof(&key, method, &htu, now_unix(), access_token, nonce).map_err(crypto_err)
    }

    async fn device_key(&self) -> Result<DeviceSigningKey, SyncApiError> {
        let cached = self
            .state
            .device_key
            .lock()
            .unwrap_or_else(|err| err.into_inner())
            .clone();
        if let Some(key) = cached {
            return Ok(key);
        }
        let key = secret_store::load_or_create_device_key(&self.state.base_url)
            .await
            .map_err(store_err)?;
        *self
            .state
            .device_key
            .lock()
            .unwrap_or_else(|err| err.into_inner()) = Some(key.clone());
        Ok(key)
    }

    async fn thumbprint_hex(&self) -> Result<String, SyncApiError> {
        Ok(hex::encode(self.device_thumbprint().await?))
    }

    /// The SHA-256 thumbprint of this device's DPoP key, which the server names the device by.
    pub async fn device_thumbprint(&self) -> Result<[u8; KEY_SIZE], SyncApiError> {
        let key = self.device_key().await?;
        key.thumbprint().map_err(crypto_err)
    }

    fn remembered_label(&self) -> Result<String, SyncApiError> {
        let guard = self
            .state
            .device_name
            .lock()
            .unwrap_or_else(|err| err.into_inner());
        let Some(name) = guard.as_deref() else {
            return Err(SyncApiError::Decode("device name was not set".to_string()));
        };
        Ok(device_label(name))
    }

    fn current_nonce(&self) -> Option<String> {
        self.state
            .nonce
            .lock()
            .unwrap_or_else(|err| err.into_inner())
            .clone()
    }

    fn remember_nonce(&self, header: Option<&str>) {
        let Some(value) = header else {
            return;
        };
        if canonical_fixed(value, KEY_SIZE).is_none() {
            return;
        }
        *self
            .state
            .nonce
            .lock()
            .unwrap_or_else(|err| err.into_inner()) = Some(value.to_string());
    }

    async fn execute(
        &self,
        method: Method,
        path: &str,
        query: Option<&str>,
        headers: Vec<(&'static str, String)>,
        body: Option<Vec<u8>>,
    ) -> Result<RawResponse, SyncApiError> {
        let (mut request, local) = self.request_builder(method, path, query, headers).await?;
        if let Some(bytes) = body {
            request = request.body(bytes);
        }
        let response = self.send_request(request, local.as_ref()).await?;
        let result = raw_response(response).await;
        if let Err(SyncApiError::Http(_)) = &result {
            self.invalidate_route(local.as_ref()).await;
        }
        result
    }

    async fn request_builder(
        &self,
        method: Method,
        path: &str,
        query: Option<&str>,
        headers: Vec<(&'static str, String)>,
    ) -> Result<(reqwest::RequestBuilder, Option<LocalEndpoint>), SyncApiError> {
        require_path(path)?;
        let local = match &self.state.private_route {
            Some(route) => route.endpoint(false, Self::http_builder()).await?,
            None => None,
        };
        let local_base = local.as_ref().map(|endpoint| format!("https://{}", endpoint.address));
        let base = local_base.as_deref().unwrap_or(&self.state.base_url);
        let url = match query {
            Some(value) if !value.is_empty() => format!("{base}{path}?{value}"),
            _ => format!("{base}{path}"),
        };
        let mut header_map = HeaderMap::new();
        let custom_headers = secret_store::load_custom_headers_for(&self.state.base_url)
            .await
            .map_err(|err| SyncApiError::HeadersUnavailable(err.to_string()))?;
        for custom in custom_headers {
            if let (Ok(name), Ok(value)) = (
                HeaderName::from_bytes(custom.name.as_bytes()),
                HeaderValue::from_str(&custom.value),
            ) {
                header_map.append(name, value);
            }
        }
        for (name, value) in headers {
            let header_name = HeaderName::from_bytes(name.as_bytes())
                .map_err(|_| SyncApiError::Decode("invalid request header".to_string()))?;
            let header_value = HeaderValue::from_str(&value)
                .map_err(|_| SyncApiError::Decode("invalid request header".to_string()))?;
            header_map.insert(header_name, header_value);
        }
        let http = if let Some(endpoint) = &local {
            header_map.remove(reqwest::header::COOKIE);
            header_map.insert(HeaderName::from_static(SESSION_HEADER), endpoint.session.clone());
            endpoint.client.clone()
        } else {
            self.state.http.clone()
        };
        Ok((http.request(method, url).headers(header_map), local))
    }

    async fn invalidate_route(&self, failed: Option<&LocalEndpoint>) {
        if let (Some(route), Some(endpoint)) = (&self.state.private_route, failed) {
            // Reconnect on the next request without replaying an operation whose outcome is unknown.
            route.invalidate(endpoint).await;
        }
    }

    /// One request of a file transfer. The body, when there is one, is read from `upload` in pieces. A response
    /// that is not a success is turned into its error; a success is handed back unread, to be streamed.
    async fn file_request(
        &self,
        method: Method,
        keys: &AccountKeys,
        path: &str,
        headers: Vec<(&'static str, String)>,
        upload: Option<FileBody<'_>>,
    ) -> Result<reqwest::Response, SyncApiError> {
        let token = self.token_for(keys, None).await?;
        let mut response = self
            .file_attempt(method.clone(), path, &token, headers.clone(), upload)
            .await?;
        if response.status().as_u16() == 401 {
            let err = error_from_raw(&raw_response(response).await?);
            if matches!(err, SyncApiError::OidcRequired | SyncApiError::Unreachable) || is_invalid_dpop(&err) {
                return Err(err);
            }
            let next = self.token_for(keys, Some(token.as_str())).await?;
            if next == token {
                return Err(err);
            }
            response = self.file_attempt(method, path, &next, headers, upload).await?;
        }
        if response.status().is_success() {
            Ok(response)
        } else {
            Err(error_from_raw(&raw_response(response).await?))
        }
    }

    async fn file_attempt(
        &self,
        method: Method,
        path: &str,
        token: &str,
        mut headers: Vec<(&'static str, String)>,
        upload: Option<FileBody<'_>>,
    ) -> Result<reqwest::Response, SyncApiError> {
        let proof = self.dpop(method.as_str(), path, Some(token), None).await?;
        headers.push(("Authorization", format!("DPoP {token}")));
        headers.push(("DPoP", proof));
        let (request, local) = self.request_builder(method, path, None, headers).await?;
        let mut request = request.timeout(Duration::from_secs(FILE_TRANSFER_TIMEOUT_SECONDS));
        match upload {
            Some(FileBody::Bytes(bytes)) => request = request.body(bytes.to_vec()),
            Some(FileBody::Range { path, start, length }) => {
                let mut source = tokio::fs::File::open(path)
                    .await
                    .map_err(|err| SyncApiError::Decode(format!("could not read the file to send: {err}")))?;
                source
                    .seek(SeekFrom::Start(start))
                    .await
                    .map_err(|err| SyncApiError::Decode(format!("could not read the file to send: {err}")))?;
                request = request
                    .header(reqwest::header::CONTENT_LENGTH, length)
                    .body(reqwest::Body::wrap_stream(file_pieces(source.take(length))));
            }
            Some(FileBody::Resealed { source, descriptor, offset, length }) => {
                request = request.body(reseal_part(source, descriptor, offset, length).await?);
            }
            None => {}
        }
        self.send_request(request, local.as_ref()).await
    }

    async fn send_request(
        &self,
        request: reqwest::RequestBuilder,
        local: Option<&LocalEndpoint>,
    ) -> Result<reqwest::Response, SyncApiError> {
        match request.send().await {
            Ok(response) => {
                // The local reverse proxy emits an empty 502 if the peer cannot be reached.
                if response.status() == reqwest::StatusCode::BAD_GATEWAY
                    && response.content_length() == Some(0)
                    && !response.headers().contains_key(reqwest::header::CONTENT_TYPE)
                {
                    self.invalidate_route(local).await;
                }
                Ok(response)
            }
            Err(err) => {
                self.invalidate_route(local).await;
                Err(err.into())
            }
        }
    }
}

/// Where the sealed bytes of an upload are: in memory, or in a file that is read in pieces.
#[derive(Clone, Copy)]
pub enum SealedSource<'a> {
    Memory(&'a [u8]),
    Disk(&'a Path),
    /// The file's own bytes at `source`, sealed under the id and key of `descriptor` as each part is sent.
    Resealed { source: &'a Path, descriptor: &'a FileDescriptor },
}

impl<'a> SealedSource<'a> {
    fn part(&self, offset: u64, length: u64) -> Result<FileBody<'a>, SyncApiError> {
        match *self {
            Self::Memory(bytes) => {
                let start = usize::try_from(offset).map_err(|_| SyncApiError::Decode("the file is too large".to_string()))?;
                let end = usize::try_from(offset + length)
                    .map_err(|_| SyncApiError::Decode("the file is too large".to_string()))?;
                bytes
                    .get(start..end)
                    .map(FileBody::Bytes)
                    .ok_or_else(|| SyncApiError::Decode("the server holds more of a file than it was sent".to_string()))
            }
            Self::Disk(path) => Ok(FileBody::Range {
                path,
                start: offset,
                length,
            }),
            Self::Resealed { source, descriptor } => Ok(FileBody::Resealed {
                source,
                descriptor,
                offset,
                length,
            }),
        }
    }
}

/// What a file request sends: bytes held in memory, a stretch of a file, or a stretch of a sealed file that is
/// sealed from the file's own bytes as it goes.
#[derive(Clone, Copy)]
enum FileBody<'a> {
    Bytes(&'a [u8]),
    Range { path: &'a Path, start: u64, length: u64 },
    Resealed { source: &'a Path, descriptor: &'a FileDescriptor, offset: u64, length: u64 },
}

/// The sealed bytes from `offset` for `length` bytes: the file's own bytes are read from the position of the chunk
/// that `offset` falls on and sealed again under the original id and key.
async fn reseal_part(source: &Path, descriptor: &FileDescriptor, offset: u64, length: u64) -> Result<Vec<u8>, SyncApiError> {
    let unreadable = |err: std::io::Error| SyncApiError::Decode(format!("could not read the file to send: {err}"));
    let first_chunk = offset.saturating_sub(SEALED_HEADER_BYTES) / SEALED_CHUNK_BYTES;
    let header = if offset == 0 { SEALED_HEADER_BYTES } else { 0 };
    let sealed_chunks = (length - header).div_ceil(SEALED_CHUNK_BYTES);
    let plain_length = length - header - sealed_chunks * TAG_SIZE as u64;
    let plain_length = usize::try_from(plain_length).map_err(|_| SyncApiError::Decode("the file is too large".to_string()))?;
    let mut input = tokio::fs::File::open(source).await.map_err(unreadable)?;
    input
        .seek(SeekFrom::Start(first_chunk * FILE_CHUNK_SIZE as u64))
        .await
        .map_err(unreadable)?;
    let mut plain = vec![0u8; plain_length];
    input.read_exact(&mut plain).await.map_err(unreadable)?;
    let first_chunk = usize::try_from(first_chunk).map_err(|_| SyncApiError::Decode("the file is too large".to_string()))?;
    seal_chunks_from(descriptor, first_chunk, &plain).map_err(|err| SyncApiError::Decode(err.to_string()))
}

/// How much of a sealed file the server holds, and whether it has taken the whole file.
#[derive(Debug, Clone, Copy, Deserialize)]
struct UploadState {
    offset: u64,
    done: bool,
}

async fn upload_state(response: reqwest::Response) -> Result<UploadState, SyncApiError> {
    let raw = raw_response(response).await?;
    parse_json(&raw)
}

/// Whether the server's offset is one an upload can carry on from: the start, or between two sealed chunks. A sealed
/// file is one version byte and then chunks of the same size, the last one shorter.
fn is_sealed_boundary(offset: u64, length: u64) -> bool {
    offset == 0
        || (offset > SEALED_HEADER_BYTES
            && offset < length
            && (offset - SEALED_HEADER_BYTES) % SEALED_CHUNK_BYTES == 0)
}

/// Where the next part of an upload ends: after a few more whole chunks, or at the end of the file.
fn next_upload_end(offset: u64, length: u64) -> u64 {
    let header = if offset == 0 { SEALED_HEADER_BYTES } else { 0 };
    (offset + header + UPLOAD_CHUNKS_PER_REQUEST * SEALED_CHUNK_BYTES).min(length)
}

/// A stretch of a file read in pieces for a request body.
fn file_pieces(
    source: tokio::io::Take<tokio::fs::File>,
) -> impl futures_util::Stream<Item = Result<Vec<u8>, std::io::Error>> + Send + 'static {
    futures_util::stream::unfold(source, |mut source| async move {
        let mut piece = vec![0u8; FILE_BODY_PIECE];
        match source.read(&mut piece).await {
            Ok(0) => None,
            Ok(read) => {
                piece.truncate(read);
                Some((Ok(piece), source))
            }
            Err(err) => Some((Err(err), source)),
        }
    })
}

async fn raw_response(response: reqwest::Response) -> Result<RawResponse, SyncApiError> {
    let status = response.status().as_u16();
    let content_type = header_text(&response, "content-type");
    let dpop_nonce = header_text(&response, "dpop-nonce");
    let retry_after = header_text(&response, "retry-after");
    let body = response.bytes().await?.to_vec();
    Ok(RawResponse {
        status,
        body,
        content_type,
        dpop_nonce,
        retry_after,
    })
}

fn media_type(content_type: Option<&str>) -> Option<&str> {
    content_type
        .and_then(|value| value.split(';').next())
        .map(str::trim)
        .filter(|value| !value.is_empty())
}

fn is_json_content_type(content_type: Option<&str>) -> bool {
    media_type(content_type).is_some_and(|media| media.eq_ignore_ascii_case("application/json"))
}

fn is_html_content_type(content_type: Option<&str>) -> bool {
    media_type(content_type).is_some_and(|media| {
        media.eq_ignore_ascii_case("text/html")
            || media.eq_ignore_ascii_case("application/xhtml+xml")
    })
}

fn body_looks_like_html(body: &[u8]) -> bool {
    let body = body.strip_prefix(UTF8_BOM).unwrap_or(body);
    let trimmed = body
        .iter()
        .position(|byte| !byte.is_ascii_whitespace())
        .map(|start| &body[start..])
        .unwrap_or(&[]);
    if trimmed.is_empty() {
        return false;
    }
    let prefix = &trimmed[..trimmed.len().min(16)];
    let lower: Vec<u8> = prefix.iter().map(u8::to_ascii_lowercase).collect();
    lower.starts_with(b"<!doctype html")
        || lower.starts_with(b"<html")
        || lower.starts_with(b"<head")
        || lower.starts_with(b"<body")
        || lower.starts_with(b"<title")
}

const UTF8_BOM: &[u8] = &[0xef, 0xbb, 0xbf];

fn is_html_response(raw: &RawResponse) -> bool {
    is_html_content_type(raw.content_type.as_deref()) || body_looks_like_html(&raw.body)
}

fn is_yank_auth_error(raw: &RawResponse, code: &str) -> bool {
    if !is_json_content_type(raw.content_type.as_deref()) {
        return false;
    }
    match raw.status {
        401 => matches!(code, "unauthorized" | "invalid_dpop_proof" | "oidc-required"),
        403 => code == "forbidden" || code == DEVICE_NOT_APPROVED_CODE,
        _ => false,
    }
}

fn header_text(response: &reqwest::Response, name: &str) -> Option<String> {
    response
        .headers()
        .get(name)
        .and_then(|value| value.to_str().ok())
        .map(str::to_string)
}

fn require_path(path: &str) -> Result<(), SyncApiError> {
    if path.starts_with('/') && !path.contains('?') && !path.contains('#') {
        Ok(())
    } else {
        Err(SyncApiError::Decode("invalid sync path".to_string()))
    }
}

fn ensure_success(raw: &RawResponse) -> Result<(), SyncApiError> {
    if (200..300).contains(&raw.status) {
        if is_html_response(raw) {
            return Err(SyncApiError::Unreachable);
        }
        Ok(())
    } else {
        Err(error_from_raw(raw))
    }
}

fn parse_json<T: DeserializeOwned>(raw: &RawResponse) -> Result<T, SyncApiError> {
    ensure_success(raw)?;
    if is_html_response(raw) {
        return Err(SyncApiError::Unreachable);
    }
    serde_json::from_slice(&raw.body).map_err(|err| SyncApiError::Decode(err.to_string()))
}

fn error_from_raw(raw: &RawResponse) -> SyncApiError {
    if is_html_response(raw) || (300..400).contains(&raw.status) {
        return SyncApiError::Unreachable;
    }
    let parsed = parsed_error(raw);
    if (raw.status == 401 || raw.status == 403) && !is_yank_auth_error(raw, &parsed.error) {
        return SyncApiError::Unreachable;
    }
    if raw.status == 401 && parsed.error == "oidc-required" {
        return SyncApiError::OidcRequired;
    }
    SyncApiError::Status {
        status: raw.status,
        code: parsed.error,
        conflict_record: parsed.record.map(Box::new),
    }
}

fn parsed_error(raw: &RawResponse) -> ErrorEnvelope {
    let text = String::from_utf8_lossy(&raw.body);
    let mut parsed = serde_json::from_str::<ErrorEnvelope>(&text).unwrap_or(ErrorEnvelope {
        error: String::new(),
        record: None,
    });
    if parsed.error.is_empty() {
        parsed.error = "unknown".to_string();
    }
    parsed
}

fn is_use_nonce(raw: &RawResponse) -> bool {
    raw.status == 400 && parsed_error(raw).error == "use_dpop_nonce"
}

fn is_invalid_dpop(err: &SyncApiError) -> bool {
    matches!(err, SyncApiError::Status { status: 401, code, .. } if code == "invalid_dpop_proof")
}

async fn await_shared_grant(
    mut rx: tokio::sync::watch::Receiver<Option<SharedGrant>>,
) -> Result<StoredGrant, SyncApiError> {
    loop {
        if let Some(shared) = rx.borrow().clone() {
            return match shared.as_ref() {
                Ok(grant) => Ok(grant.clone()),
                Err(err) => Err(err.clone()),
            };
        }
        if rx.changed().await.is_err() {
            return Err(SyncApiError::Decode("token renewal ended".to_string()));
        }
    }
}

fn token_reusable(grant: &StoredGrant, rejected: Option<&str>, now: u64) -> bool {
    if rejected == Some(grant.access_token.as_str()) {
        return false;
    }
    let fresh = grant.expires_at > now.saturating_add(REFRESH_WINDOW_SECONDS);
    let replaced = rejected.is_some() && grant.expires_at > now;
    fresh || replaced
}

fn grant_usable(grant: &StoredGrant, account: &str, server: &str, thumbprint_hex: &str) -> bool {
    grant.account_id_hex == account
        && is_lower_hex(&grant.account_id_hex, ID_SIZE * 2)
        && is_lower_hex(&grant.grant_id, ID_SIZE * 2)
        && canonical_fixed(&grant.access_token, KEY_SIZE).is_some()
        && canonical_fixed(&grant.refresh_token, KEY_SIZE).is_some()
        && valid_device_name(&grant.device_name)
        && grant.server_address == server
        && is_lower_hex(&grant.key_thumbprint_hex, KEY_SIZE * 2)
        && grant.key_thumbprint_hex == thumbprint_hex
}

fn valid_enrol(token: &str) -> bool {
    !token.is_empty() && token.bytes().all(|byte| (0x21..=0x7e).contains(&byte))
}

fn valid_device_name(name: &str) -> bool {
    (1..=DEVICE_LABEL_MAX_BYTES).contains(&name.len())
        && name.chars().all(|ch| ch >= ' ' && ch != '\u{7f}')
}

/// The name this device goes by on the server: printable, at most 64 bytes.
pub fn device_label(raw: &str) -> String {
    let cleaned: String = raw
        .trim()
        .chars()
        .filter(|ch| *ch >= ' ' && *ch != '\u{7f}')
        .collect();
    let cleaned = cleaned.trim();
    if cleaned.is_empty() {
        return "Linux".to_string();
    }
    if cleaned.len() <= DEVICE_LABEL_MAX_BYTES {
        return cleaned.to_string();
    }
    let bytes = cleaned.as_bytes();
    let mut end = DEVICE_LABEL_MAX_BYTES;
    while end > 0 && (bytes[end] & 0xc0) == 0x80 {
        end -= 1;
    }
    if end == 0 {
        return "Linux".to_string();
    }
    match std::str::from_utf8(&bytes[..end]) {
        Ok(text) if !text.is_empty() => text.to_string(),
        _ => "Linux".to_string(),
    }
}

fn canonical_fixed(text: &str, size: usize) -> Option<Vec<u8>> {
    if size == 0
        || text
            .bytes()
            .any(|byte| matches!(byte, b'+' | b'/' | b'=') || byte <= b' ' || byte > 0x7e)
    {
        return None;
    }
    let raw = URL_SAFE_NO_PAD.decode(text).ok()?;
    if raw.len() != size || URL_SAFE_NO_PAD.encode(&raw) != text {
        return None;
    }
    Some(raw)
}

fn decode_fixed<const N: usize>(text: &str, size: usize) -> Option<[u8; N]> {
    let raw = canonical_fixed(text, size)?;
    raw.try_into().ok()
}

fn is_lower_hex(text: &str, chars: usize) -> bool {
    text.len() == chars && text.bytes().all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
}

fn form_body(fields: &[(&str, &str)]) -> String {
    let mut out = String::new();
    for (index, (name, value)) in fields.iter().enumerate() {
        if index > 0 {
            out.push('&');
        }
        out.push_str(&form_escape(name));
        out.push('=');
        out.push_str(&form_escape(value));
    }
    out
}

fn form_escape(value: &str) -> String {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let mut out = String::with_capacity(value.len());
    for byte in value.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'~') {
            out.push(byte as char);
        } else {
            out.push('%');
            out.push(HEX[(byte >> 4) as usize] as char);
            out.push(HEX[(byte & 0x0f) as usize] as char);
        }
    }
    out
}

fn retry_after_delay(header: Option<&str>) -> Option<Duration> {
    let seconds: u64 = header?.trim().parse().ok()?;
    Some(Duration::from_secs(seconds.min(MAX_RETRY_AFTER_SECONDS)))
}

fn now_unix() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs())
        .unwrap_or(0)
}

fn store_err(err: SecretStoreError) -> SyncApiError {
    SyncApiError::Decode(err.to_string())
}

fn crypto_err(err: CryptoError) -> SyncApiError {
    SyncApiError::Decode(err.to_string())
}

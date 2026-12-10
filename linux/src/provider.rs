// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use crate::audio;
use crate::config::Settings;
use crate::sync::crypto::random_bytes;
use crate::sync::fields::VocabularyEntry;
use std::fmt;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, PoisonError};
use std::time::Duration;
use url::{Host, Url};

pub const DEFAULT_SPEECH_MODEL: &str = "whisper-1";
pub const KEY_NOT_LOADED: &str = "Your provider key is not loaded yet";
const SPEECH_TIMEOUT: Duration = Duration::from_secs(180);
const BOUNDARY_BYTES: usize = 16;
const TRANSCRIPTIONS_PATH: &str = "/audio/transcriptions";
const FILE_NAME: &str = "speech.wav";
const FILE_TYPE: &str = "audio/wav";
const FIRST_KEY_CHAR: u8 = 0x21;
const LAST_KEY_CHAR: u8 = 0x7e;

struct KeySlot {
    key: Option<String>,
    settled: bool,
}

static KEY: Mutex<KeySlot> = Mutex::new(KeySlot { key: None, settled: false });
static ENABLED: AtomicBool = AtomicBool::new(false);

#[derive(Clone)]
pub struct Provider {
    base: String,
    host: String,
    model: String,
    key: Option<String>,
}

impl fmt::Debug for Provider {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Provider")
            .field("base", &self.base)
            .field("host", &self.host)
            .field("model", &self.model)
            .field("has_key", &self.key.is_some())
            .finish()
    }
}

/// Keeps the key the person typed, or removed. It also ends the wait for the key saved in the keyring.
pub fn set_key(key: Option<String>) {
    let mut slot = KEY.lock().unwrap_or_else(PoisonError::into_inner);
    slot.key = key;
    slot.settled = true;
}

/// Keeps the key read from the keyring, unless the person set one in the meantime.
pub fn apply_loaded_key(key: Option<String>) {
    let mut slot = KEY.lock().unwrap_or_else(PoisonError::into_inner);
    if !slot.settled {
        slot.key = key;
        slot.settled = true;
    }
}

/// Whether the key saved in the keyring has not been read yet, so a request would go without it.
pub fn key_pending() -> bool {
    !KEY.lock().unwrap_or_else(PoisonError::into_inner).settled
}

pub fn has_key() -> bool {
    KEY.lock().unwrap_or_else(PoisonError::into_inner).key.is_some()
}

/// Follows the switch in Settings, so that a meeting that is running stops using the provider when it is turned off.
pub fn set_enabled(on: bool) {
    ENABLED.store(on, Ordering::SeqCst);
}

pub fn is_enabled() -> bool {
    ENABLED.load(Ordering::SeqCst)
}

/// The host and port of an address, or `None` when it is not a usable address.
pub fn host_of(address: &str) -> Option<String> {
    endpoint(address).map(|(_, host)| host)
}

pub fn is_valid_key(key: &str) -> bool {
    key.bytes().all(|byte| (FIRST_KEY_CHAR..=LAST_KEY_CHAR).contains(&byte))
}

pub fn is_valid_address(address: &str) -> bool {
    endpoint(address).is_some()
}

pub fn configured(settings: &Settings) -> Option<Provider> {
    if !settings.speech_provider_on {
        return None;
    }
    let (base, host) = endpoint(&settings.speech_provider_address)?;
    let model = settings.speech_provider_model.trim();
    if model.is_empty() {
        return None;
    }
    let key = KEY.lock().unwrap_or_else(PoisonError::into_inner).key.clone();
    Some(Provider {
        base,
        host,
        model: model.to_string(),
        key,
    })
}

fn endpoint(address: &str) -> Option<(String, String)> {
    let url = Url::parse(address.trim()).ok()?;
    let secure = url.scheme() == "https";
    let loopback_http = url.scheme() == "http"
        && match url.host()? {
            Host::Domain(name) => name == "localhost",
            Host::Ipv4(ip) => ip.is_loopback(),
            Host::Ipv6(ip) => ip.is_loopback(),
        };
    if !(secure || loopback_http)
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return None;
    }
    let host = url.host_str()?;
    let authority = match url.port() {
        Some(port) => format!("{host}:{port}"),
        None => host.to_string(),
    };
    let base = format!("{}{}", url.origin().ascii_serialization(), url.path().trim_end_matches('/'));
    Some((base, authority))
}

pub fn transcribe(
    provider: &Provider,
    language: Option<&str>,
    vocabulary: &[VocabularyEntry],
    pcm: &[f32],
) -> Result<String, String> {
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().map_err(|err| {
        eprintln!("yank: could not start a request to the provider: {err}");
        "Could not reach your provider".to_string()
    })?;
    runtime.block_on(send(provider, language, vocabulary, pcm))
}

async fn send(
    provider: &Provider,
    language: Option<&str>,
    vocabulary: &[VocabularyEntry],
    pcm: &[f32],
) -> Result<String, String> {
    let boundary = format!("yank-{}", hex::encode(random_bytes::<BOUNDARY_BYTES>()));
    let prompt = vocabulary.iter().map(|entry| entry.term.as_str()).collect::<Vec<_>>().join(", ");
    let language = language.and_then(|tag| tag.split('-').next()).map(str::to_lowercase);
    let body = multipart_body(
        &boundary,
        &audio::wav_bytes(pcm),
        &provider.model,
        language.as_deref(),
        (!prompt.is_empty()).then_some(prompt.as_str()),
    );
    let client = reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .timeout(SPEECH_TIMEOUT)
        .build()
        .map_err(|err| {
            eprintln!("yank: could not prepare a request to the provider: {err}");
            "Could not reach your provider".to_string()
        })?;
    let mut request = client
        .post(format!("{}{TRANSCRIPTIONS_PATH}", provider.base))
        .header(reqwest::header::CONTENT_TYPE, format!("multipart/form-data; boundary={boundary}"))
        .body(body);
    if let Some(key) = &provider.key {
        request = request.bearer_auth(key);
    }
    let response = request.send().await.map_err(|err| {
        eprintln!("yank: could not reach {}: {err}", provider.host);
        format!("Could not reach {}", provider.host)
    })?;
    let status = response.status();
    if status == reqwest::StatusCode::UNAUTHORIZED || status == reqwest::StatusCode::FORBIDDEN {
        return Err(format!("{} did not accept the key", provider.host));
    }
    if !status.is_success() {
        eprintln!("yank: {} answered {status}", provider.host);
        return Err(format!("{} could not answer ({})", provider.host, status.as_u16()));
    }
    let reply: serde_json::Value = response.json().await.map_err(|err| {
        eprintln!("yank: {} sent an answer that could not be read: {err}", provider.host);
        format!("{} sent no text", provider.host)
    })?;
    reply
        .get("text")
        .and_then(serde_json::Value::as_str)
        .map(|text| text.trim().to_string())
        .ok_or_else(|| format!("{} sent no text", provider.host))
}

fn multipart_body(boundary: &str, wav: &[u8], model: &str, language: Option<&str>, prompt: Option<&str>) -> Vec<u8> {
    let mut body = Vec::with_capacity(wav.len() + 1024);
    body.extend_from_slice(
        format!(
            "--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"{FILE_NAME}\"\r\nContent-Type: {FILE_TYPE}\r\n\r\n"
        )
        .as_bytes(),
    );
    body.extend_from_slice(wav);
    body.extend_from_slice(b"\r\n");
    for (name, value) in [("model", Some(model)), ("language", language), ("prompt", prompt)] {
        if let Some(value) = value {
            body.extend_from_slice(
                format!("--{boundary}\r\nContent-Disposition: form-data; name=\"{name}\"\r\n\r\n{value}\r\n").as_bytes(),
            );
        }
    }
    body.extend_from_slice(format!("--{boundary}--\r\n").as_bytes());
    body
}

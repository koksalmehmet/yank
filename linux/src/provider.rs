// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use crate::audio;
use crate::config::Settings;
use crate::sync::crypto::random_bytes;
use crate::sync::fields::VocabularyEntry;
use std::sync::Mutex;
use std::time::Duration;
use url::{Host, Url};

pub const DEFAULT_SPEECH_MODEL: &str = "whisper-1";
const SPEECH_TIMEOUT: Duration = Duration::from_secs(180);
const BOUNDARY_BYTES: usize = 16;
const TRANSCRIPTIONS_PATH: &str = "/audio/transcriptions";
const FILE_NAME: &str = "speech.wav";
const FILE_TYPE: &str = "audio/wav";
const FIRST_KEY_CHAR: u8 = 0x21;
const LAST_KEY_CHAR: u8 = 0x7e;

static KEY: Mutex<Option<String>> = Mutex::new(None);

#[derive(Debug, Clone)]
pub struct Provider {
    base: String,
    host: String,
    model: String,
    key: Option<String>,
}

pub fn set_key(key: Option<String>) {
    match KEY.lock() {
        Ok(mut slot) => *slot = key,
        Err(_) => eprintln!("yank: the provider key could not be kept"),
    }
}

pub fn has_key() -> bool {
    KEY.lock().is_ok_and(|slot| slot.is_some())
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
    let key = KEY.lock().ok().and_then(|slot| slot.clone());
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

// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! Capturing part of the screen, the text in it and a colour from it, through the desktop's own portals.

use ashpd::desktop::Color;
use ashpd::desktop::screenshot::Screenshot;
use ashpd::desktop::ResponseError;
use gtk4::gio;
use gtk4::prelude::*;
use std::path::Path;
use std::process::Stdio;
use std::sync::OnceLock;
use tokio::io::AsyncWriteExt;
use tokio::process::Command;

const TESSERACT: &str = "tesseract";
const ZBARIMG: &str = "zbarimg";
/// What `zbarimg` exits with when the picture holds no code.
const ZBARIMG_NO_CODE_STATUS: i32 = 4;
const QR_PICTURE_MODE: u32 = 0o600;
/// The largest picture Yank keeps as a clip, the same limit as for a copied image.
const MAX_CAPTURE_BYTES: usize = 16 * 1024 * 1024;
const MAX_COLOUR_CHANNEL: f64 = 255.0;

pub const CAPTURE_UNAVAILABLE: &str = "This desktop cannot capture the screen";
pub const CAPTURE_TOO_LARGE: &str = "That capture is too large";
pub const NO_TEXT_FOUND: &str = "No text found";
pub const NO_QR_FOUND: &str = "No QR code found";

/// What a capture came to: something, or nothing because the person closed the picker.
pub enum Captured<T> {
    Done(T),
    Cancelled,
}

/// Whether Tesseract is installed. Without it "Grab text" is not offered.
pub fn text_recognition_available() -> bool {
    static INSTALLED: OnceLock<bool> = OnceLock::new();
    *INSTALLED.get_or_init(|| program_installed(TESSERACT))
}

/// Whether ZBar is installed. Without it "Read QR code" is not offered.
pub fn qr_reading_available() -> bool {
    static INSTALLED: OnceLock<bool> = OnceLock::new();
    *INSTALLED.get_or_init(|| program_installed(ZBARIMG))
}

fn program_installed(name: &str) -> bool {
    std::env::var_os("PATH").is_some_and(|paths| std::env::split_paths(&paths).any(|dir| dir.join(name).is_file()))
}

/// Lets the person select an area and returns it as a PNG.
pub async fn capture_area() -> Result<Captured<Vec<u8>>, String> {
    let request = match Screenshot::request().interactive(true).modal(true).send().await {
        Ok(request) => request,
        Err(err) => return Err(portal_failure("screenshot", &err)),
    };
    let screenshot = match request.response() {
        Ok(screenshot) => screenshot,
        Err(ashpd::Error::Response(ResponseError::Cancelled)) => return Ok(Captured::Cancelled),
        Err(err) => return Err(portal_failure("screenshot", &err)),
    };
    let Some(path) = gio::File::for_uri(screenshot.uri().as_str()).path() else {
        return Err(CAPTURE_UNAVAILABLE.to_string());
    };
    let bytes = tokio::fs::read(&path).await.map_err(|err| {
        eprintln!("yank: could not read the capture: {err}");
        CAPTURE_UNAVAILABLE.to_string()
    })?;
    remove_if_temporary(&path).await;
    if bytes.len() > MAX_CAPTURE_BYTES {
        return Err(CAPTURE_TOO_LARGE.to_string());
    }
    Ok(Captured::Done(bytes))
}

/// Lets the person select an area and returns the text in it.
pub async fn grab_text() -> Result<Captured<String>, String> {
    match capture_area().await? {
        Captured::Done(image) => recognise_text(image).await.map(Captured::Done),
        Captured::Cancelled => Ok(Captured::Cancelled),
    }
}

/// Lets the person select an area and returns what the QR code in it holds.
pub async fn read_qr() -> Result<Captured<String>, String> {
    match capture_area().await? {
        Captured::Done(image) => decode_qr(image).await.map(Captured::Done),
        Captured::Cancelled => Ok(Captured::Cancelled),
    }
}

/// What the QR code in a picture holds, read by ZBar. The picture waits in the private runtime folder while it is read.
async fn decode_qr(image: Vec<u8>) -> Result<String, String> {
    let path = gtk4::glib::user_runtime_dir().join(format!("yank-qr-{}.png", std::process::id()));
    write_private(&path, &image).await.map_err(|err| {
        eprintln!("yank: could not prepare the picture for ZBar: {err}");
        "Could not read the QR code".to_string()
    })?;
    let output = Command::new(ZBARIMG)
        .args(["--quiet", "--raw", "--oneshot", "-Sdisable", "-Sqrcode.enable"])
        .arg(&path)
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .output()
        .await;
    if let Err(err) = tokio::fs::remove_file(&path).await {
        eprintln!("yank: could not remove the picture read by ZBar: {err}");
    }
    let output = output.map_err(|err| {
        eprintln!("yank: could not run {ZBARIMG}: {err}");
        "Could not read the QR code".to_string()
    })?;
    if output.status.code() == Some(ZBARIMG_NO_CODE_STATUS) {
        return Err(NO_QR_FOUND.to_string());
    }
    if !output.status.success() {
        eprintln!("yank: {ZBARIMG} failed ({})", output.status);
        return Err("Could not read the QR code".to_string());
    }
    let text = String::from_utf8_lossy(&output.stdout).trim().to_string();
    if text.is_empty() {
        return Err(NO_QR_FOUND.to_string());
    }
    Ok(text)
}

async fn write_private(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let mut file = tokio::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(QR_PICTURE_MODE)
        .open(path)
        .await?;
    file.write_all(bytes).await?;
    file.flush().await
}

/// The text in a picture, read by Tesseract. The picture goes in on its standard input.
async fn recognise_text(image: Vec<u8>) -> Result<String, String> {
    let mut child = Command::new(TESSERACT)
        .args(["stdin", "stdout"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .map_err(|err| {
            eprintln!("yank: could not start tesseract: {err}");
            "Could not read the text".to_string()
        })?;
    if let Some(mut stdin) = child.stdin.take() {
        // Tesseract may stop reading once it has what it needs; the output tells whether it worked.
        if let Err(err) = stdin.write_all(&image).await {
            eprintln!("yank: tesseract stopped reading early: {err}");
        }
    }
    let output = child.wait_with_output().await.map_err(|err| {
        eprintln!("yank: tesseract did not finish: {err}");
        "Could not read the text".to_string()
    })?;
    if !output.status.success() {
        eprintln!("yank: tesseract failed ({})", output.status);
        return Err("Could not read the text".to_string());
    }
    let text = String::from_utf8_lossy(&output.stdout).trim().to_string();
    if text.is_empty() {
        return Err(NO_TEXT_FOUND.to_string());
    }
    Ok(text)
}

/// Lets the person pick a colour on screen and returns it as `#RRGGBB`.
pub async fn pick_colour() -> Result<Captured<String>, String> {
    let request = match Color::pick().send().await {
        Ok(request) => request,
        Err(err) => return Err(portal_failure("colour picker", &err)),
    };
    let colour = match request.response() {
        Ok(colour) => colour,
        Err(ashpd::Error::Response(ResponseError::Cancelled)) => return Ok(Captured::Cancelled),
        Err(err) => return Err(portal_failure("colour picker", &err)),
    };
    Ok(Captured::Done(format!(
        "#{:02X}{:02X}{:02X}",
        channel_byte(colour.red()),
        channel_byte(colour.green()),
        channel_byte(colour.blue())
    )))
}

fn channel_byte(value: f64) -> u8 {
    (value.clamp(0.0, 1.0) * MAX_COLOUR_CHANNEL).round() as u8
}

fn portal_failure(what: &str, err: &ashpd::Error) -> String {
    eprintln!("yank: the {what} portal failed: {err}");
    CAPTURE_UNAVAILABLE.to_string()
}

/// The portal may leave its picture in a temporary or cache folder; Yank keeps the picture itself, so that copy goes.
/// A picture saved anywhere else is the person's and stays.
async fn remove_if_temporary(path: &Path) {
    let cache = gtk4::glib::user_cache_dir();
    if !(path.starts_with(std::env::temp_dir()) || path.starts_with(cache)) {
        return;
    }
    if let Err(err) = tokio::fs::remove_file(path).await {
        eprintln!("yank: could not remove the temporary capture: {err}");
    }
}

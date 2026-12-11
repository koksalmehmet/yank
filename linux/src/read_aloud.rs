// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! Speaking text with the voice the desktop has, through speech-dispatcher's `spd-say`, when it is installed.

use std::process::Stdio;
use tokio::io::AsyncWriteExt;
use tokio::process::Command;

const SPEAKER: &str = "spd-say";

/// Whether speech-dispatcher is installed.
pub fn is_available() -> bool {
    std::env::var_os("PATH").is_some_and(|path| std::env::split_paths(&path).any(|dir| dir.join(SPEAKER).is_file()))
}

/// Speaks one passage and returns when it has been said. Dropping the future ends the speech.
pub async fn speak(passage: &str) -> Result<(), String> {
    let mut child = Command::new(SPEAKER)
        .args(["--wait", "--pipe-mode"])
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .map_err(|err| {
            eprintln!("yank: could not start {SPEAKER}: {err}");
            "Could not start the voice".to_string()
        })?;
    if let Some(mut stdin) = child.stdin.take() {
        stdin.write_all(passage.as_bytes()).await.map_err(|err| {
            eprintln!("yank: could not give {SPEAKER} the text: {err}");
            "Could not read the text aloud".to_string()
        })?;
        stdin.write_all(b"\n").await.map_err(|err| {
            eprintln!("yank: could not give {SPEAKER} the text: {err}");
            "Could not read the text aloud".to_string()
        })?;
    }
    let status = child.wait().await.map_err(|err| {
        eprintln!("yank: {SPEAKER} did not finish: {err}");
        "The voice stopped".to_string()
    })?;
    if status.success() {
        Ok(())
    } else {
        Err("The voice could not read that".to_string())
    }
}

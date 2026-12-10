// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! Sends what is on the clipboard to Claude Code or Codex as the first prompt of a session in the person's
//! terminal. The prompt is written to a file only the person can read. A small fixed script reads that file into
//! one argument and deletes it, so the content is never part of a command line, and the folder and the file's
//! path are passed as separate arguments, never put into a shell string.

use super::*;
use crate::agent_cli::{self, AgentCli, AgentLocation};
use crate::sync::saved::{KIND_NOTE, KIND_PAGE};
use gtk4::gdk;
use std::fs;
use std::io::Write;
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, SystemTime};

const HAND_OFF_DIRECTORY: &str = "yank-hand-off";
const PRIVATE_DIRECTORY_MODE: u32 = 0o700;
const PRIVATE_FILE_MODE: u32 = 0o600;
const STALE_AGE: Duration = Duration::from_secs(24 * 60 * 60);
/// The most clipboard text that goes into the prompt. Linux limits one argument to 128 KiB, and the prompt is one.
const MAX_CLIPBOARD_PROMPT_BYTES: usize = 100 * 1024;
const PROMPT_INTRO: &str = "I copied this on my computer. Read it, then ask me what I want done with it.";
const NOTHING_TO_HAND_OFF: &str = "Nothing on the clipboard to hand off";
const CLIPBOARD_HEADING: &str = "Clipboard";
const CLIP_HEADING: &str = "Clip";
const SAVED_HEADING: &str = "Saved item";
const NOTHING_TO_READ_IN_ITEM: &str = "There is no text in that item to hand off";
const CLIPBOARD_IS_PRIVATE: &str = "The clipboard holds something private, so Yank did not hand it off";
const NO_AGENTS: &str = "No Claude Code or Codex found on this computer";
const NO_TERMINAL: &str = "No terminal found to start the agent in";
const FOLDER_TITLE: &str = "Choose a folder for the session";
const FOLDER_ACTION: &str = "Start";
const CANCEL_RESPONSE: &str = "cancel";
/// Runs as `sh -c <script> yank-hand-off <prompt file> <agent command>`: reads the prompt into one argument,
/// deletes the file and replaces itself by the agent.
const LAUNCH_SCRIPT: &str = "prompt=$(cat -- \"$1\") || exit 1\nrm -f -- \"$1\"\nexec \"$2\" \"$prompt\"";

/// How a terminal is told which folder to start in and which command to run.
struct Terminal {
    program: &'static str,
    /// Arguments that come before everything else.
    prefix: &'static [&'static str],
    folder: FolderFlag,
    /// Arguments that come before the command to run.
    run: &'static [&'static str],
}

enum FolderFlag {
    /// `--working-directory=<folder>` as one argument.
    Joined(&'static str),
    /// `--workdir <folder>` as two arguments.
    Separate(&'static str),
    /// The terminal starts in the folder Yank started it in.
    Inherit,
}

const TERMINALS: [Terminal; 9] = [
    Terminal { program: "gnome-terminal", prefix: &[], folder: FolderFlag::Joined("--working-directory="), run: &["--"] },
    Terminal { program: "konsole", prefix: &[], folder: FolderFlag::Separate("--workdir"), run: &["-e"] },
    Terminal { program: "kitty", prefix: &[], folder: FolderFlag::Separate("--directory"), run: &[] },
    Terminal { program: "alacritty", prefix: &[], folder: FolderFlag::Separate("--working-directory"), run: &["-e"] },
    Terminal { program: "foot", prefix: &[], folder: FolderFlag::Joined("--working-directory="), run: &[] },
    Terminal { program: "wezterm", prefix: &["start"], folder: FolderFlag::Separate("--cwd"), run: &["--"] },
    Terminal { program: "xfce4-terminal", prefix: &[], folder: FolderFlag::Joined("--working-directory="), run: &["-x"] },
    Terminal { program: "x-terminal-emulator", prefix: &[], folder: FolderFlag::Inherit, run: &["-e"] },
    Terminal { program: "xterm", prefix: &[], folder: FolderFlag::Inherit, run: &["-e"] },
];

/// What is handed off: what was on the clipboard, or the clip or the Saved item the person picked.
struct Copied {
    text: Option<String>,
    picture_png: Option<Vec<u8>>,
    /// The program the text was copied in, when it is known.
    source: Option<String>,
    /// What the text is called in the prompt.
    heading: &'static str,
}

impl AppContext {
    pub(super) fn hand_off_to_agent(&self) {
        let ctx = self.clone();
        glib::spawn_future_local(async move {
            let outcome = match ctx.read_copied().await {
                Ok(copied) => ctx.run_hand_off(copied).await,
                Err(message) => Err(message),
            };
            if let Err(message) = outcome {
                ctx.tell(&message);
            }
            ctx.hide_panel();
        });
    }

    /// Hands a clip of the panel to an agent: its text, or its picture.
    pub fn hand_off_clip(&self, clip: &ClipItem) {
        let copied = Copied {
            text: clip.text_content.clone().filter(|text| !text.is_empty()),
            picture_png: clip.image_bytes.clone(),
            source: clip.source_app.clone(),
            heading: CLIP_HEADING,
        };
        self.hand_off_item(copied);
    }

    /// Hands an item of Saved to an agent: a note's text, or a page's text, or its address when it has none.
    pub fn hand_off_saved(&self, id: &str) {
        let Some(stored) = self.saved_record(id) else {
            return;
        };
        let text = match stored.record.kind.as_str() {
            KIND_NOTE => Some(stored.record.text()),
            KIND_PAGE => self.saved_page_text(id).or_else(|| stored.record.address()),
            _ => None,
        };
        let Some(text) = text.filter(|text| !text.is_empty()) else {
            self.tell(NOTHING_TO_READ_IN_ITEM);
            return;
        };
        self.hand_off_item(Copied {
            text: Some(text),
            picture_png: None,
            source: None,
            heading: SAVED_HEADING,
        });
    }

    fn hand_off_item(&self, copied: Copied) {
        let ctx = self.clone();
        glib::spawn_future_local(async move {
            if let Err(message) = ctx.run_hand_off(copied).await {
                ctx.tell(&message);
            }
            ctx.hide_panel();
        });
    }

    async fn run_hand_off(&self, copied: Copied) -> Result<(), String> {
        if copied.text.is_none() && copied.picture_png.is_none() {
            return Err(NOTHING_TO_HAND_OFF.to_string());
        }
        let location = self.agent_location(false).await.ok_or_else(|| NO_AGENTS.to_string())?;
        let Some(agent) = self.pick_agent(&location).await else {
            return Ok(());
        };
        let executable = location
            .executable(agent)
            .ok_or_else(|| NO_AGENTS.to_string())?
            .to_path_buf();
        let Some(folder) = self.pick_folder().await else {
            return Ok(());
        };
        let prompt = self.prompt_text(&copied)?;
        let search_path = location.search_path.clone();
        let started = self
            .on_runtime(async move { start_in_terminal(&folder, &executable, &search_path, &prompt) })
            .await
            .unwrap_or(Err(NO_TERMINAL.to_string()));
        started.inspect_err(|message| eprintln!("yank: could not hand off to {}: {message}", agent.title()))
    }

    async fn read_copied(&self) -> Result<Copied, String> {
        let Some(display) = gdk::Display::default() else {
            return Ok(Copied { text: None, picture_png: None, source: None, heading: CLIPBOARD_HEADING });
        };
        let clipboard = display.clipboard();
        if crate::clipboard::holds_private_content(&clipboard).await {
            return Err(CLIPBOARD_IS_PRIVATE.to_string());
        }
        let text = match clipboard.read_text_future().await {
            Ok(text) => text.map(|text| text.to_string()).filter(|text| !text.is_empty()),
            Err(_) => None,
        };
        let picture_png = match clipboard.read_texture_future().await {
            Ok(Some(texture)) => Some(texture.save_to_png_bytes().to_vec()),
            Ok(None) | Err(_) => None,
        };
        let source = text.as_deref().and_then(|text| self.source_of_latest_clip(text));
        Ok(Copied { text, picture_png, source, heading: CLIPBOARD_HEADING })
    }

    /// Where the agents' commands are: as remembered, or, when nothing is remembered or `refresh` is set, as the
    /// login shell says.
    pub(super) async fn agent_location(&self, refresh: bool) -> Option<AgentLocation> {
        if !refresh && let Some(location) = agent_cli::remembered(&self.settings.borrow()) {
            return Some(location);
        }
        let location = match self.on_runtime(agent_cli::locate()).await? {
            Ok(location) => location?,
            Err(message) => {
                eprintln!("yank: {message}");
                return None;
            }
        };
        self.update_settings(|settings| agent_cli::remember(settings, &location));
        Some(location)
    }

    /// The agent to hand off to: the only one there is, or the one the person picks. `None` when they cancel.
    async fn pick_agent(&self, location: &AgentLocation) -> Option<AgentCli> {
        let found: Vec<AgentCli> = location.executables.iter().map(|(agent, _)| *agent).collect();
        if let [only] = found.as_slice() {
            return Some(*only);
        }
        let dialog = adw::AlertDialog::new(Some("Hand off to"), None);
        for agent in &found {
            dialog.add_response(agent.program(), agent.title());
        }
        dialog.add_response(CANCEL_RESPONSE, "Cancel");
        dialog.set_close_response(CANCEL_RESPONSE);
        let parent = self.active_parent_widget();
        let response = dialog.choose_future(parent.as_ref()).await;
        AgentCli::from_program(response.as_str())
    }

    async fn pick_folder(&self) -> Option<PathBuf> {
        let dialog = gtk4::FileDialog::builder()
            .title(FOLDER_TITLE)
            .accept_label(FOLDER_ACTION)
            .build();
        let remembered = self.settings.borrow().hand_off_folder.clone();
        if !remembered.is_empty() {
            dialog.set_initial_folder(Some(&gio::File::for_path(&remembered)));
        }
        let parent = self.panel.borrow().as_ref().map(|panel| panel.widget().clone());
        let chosen = dialog.select_folder_future(parent.as_ref()).await.ok()?;
        let path = chosen.path()?;
        self.update_settings(|settings| settings.hand_off_folder = path.to_string_lossy().into_owned());
        Some(path)
    }

    /// The prompt: what was copied, where it came from, and the path of a picture when the clipboard holds one.
    fn prompt_text(&self, copied: &Copied) -> Result<String, String> {
        let directory = hand_off_directory()?;
        let mut prompt = String::from(PROMPT_INTRO);
        if let Some(text) = &copied.text {
            prompt.push_str(&format!("\n\n{}:\n\n", copied.heading));
            let shown = &text[..crate::sync::saved::floor_char_boundary(text, MAX_CLIPBOARD_PROMPT_BYTES)];
            prompt.push_str(shown);
            if shown.len() < text.len() {
                prompt.push_str("\n\n[The text was too long and is cut here.]");
            }
            if let Some(app) = &copied.source {
                prompt.push_str(&format!("\n\nI copied it in {app}."));
            }
        }
        if let Some(png) = &copied.picture_png {
            let file = directory.join(format!("{}.png", random_name()));
            write_private_file(&file, png)?;
            prompt.push_str(&format!("\n\nA picture I copied is saved at {}.", file.display()));
        }
        Ok(prompt)
    }

    fn source_of_latest_clip(&self, text: &str) -> Option<String> {
        let clip = self.storage.borrow().latest_live_clip().ok().flatten()?;
        (clip.text_content.as_deref() == Some(text))
            .then_some(clip.source_app)
            .flatten()
    }
}

/// Writes the prompt to a private file and starts the agent in a terminal, in `folder`.
fn start_in_terminal(folder: &Path, executable: &Path, search_path: &str, prompt: &str) -> Result<(), String> {
    let directory = hand_off_directory()?;
    let prompt_file = directory.join(format!("{}.prompt", random_name()));
    write_private_file(&prompt_file, prompt.as_bytes())?;
    let started = launch(folder, executable, search_path, &prompt_file);
    if started.is_err()
        && let Err(err) = fs::remove_file(&prompt_file)
    {
        eprintln!("yank: could not remove the prompt file: {err}");
    }
    started
}

fn launch(folder: &Path, executable: &Path, search_path: &str, prompt_file: &Path) -> Result<(), String> {
    let terminal = TERMINALS
        .iter()
        .find(|terminal| program_on_path(terminal.program))
        .ok_or_else(|| NO_TERMINAL.to_string())?;
    let mut command = Command::new(terminal.program);
    command.args(terminal.prefix);
    match terminal.folder {
        FolderFlag::Joined(flag) => {
            let mut argument = std::ffi::OsString::from(flag);
            argument.push(folder);
            command.arg(argument);
        }
        FolderFlag::Separate(flag) => {
            command.arg(flag).arg(folder);
        }
        FolderFlag::Inherit => {}
    }
    command
        .args(terminal.run)
        .arg("env")
        .arg(format!("PATH={search_path}"))
        .args(["sh", "-c", LAUNCH_SCRIPT, "yank-hand-off"])
        .arg(prompt_file)
        .arg(executable)
        .current_dir(folder);
    command.spawn().map(drop).map_err(|err| {
        eprintln!("yank: could not start {}: {err}", terminal.program);
        NO_TERMINAL.to_string()
    })
}

fn program_on_path(name: &str) -> bool {
    std::env::var_os("PATH").is_some_and(|paths| std::env::split_paths(&paths).any(|dir| dir.join(name).is_file()))
}

/// Yank's private folder for prompts and pictures. Files older than a day are removed.
fn hand_off_directory() -> Result<PathBuf, String> {
    let base = glib::user_runtime_dir();
    let directory = base.join(HAND_OFF_DIRECTORY);
    match fs::DirBuilder::new().mode(PRIVATE_DIRECTORY_MODE).create(&directory) {
        Ok(()) => {}
        Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => {}
        Err(err) => {
            eprintln!("yank: could not make the hand-off folder: {err}");
            return Err("Could not prepare the hand-off".to_string());
        }
    }
    remove_stale_files(&directory);
    Ok(directory)
}

fn remove_stale_files(directory: &Path) {
    let Ok(entries) = fs::read_dir(directory) else {
        return;
    };
    let now = SystemTime::now();
    for entry in entries.filter_map(Result::ok) {
        let stale = entry
            .metadata()
            .and_then(|meta| meta.modified())
            .ok()
            .and_then(|modified| now.duration_since(modified).ok())
            .is_some_and(|age| age > STALE_AGE);
        if stale && let Err(err) = fs::remove_file(entry.path()) {
            eprintln!("yank: could not remove an old hand-off file: {err}");
        }
    }
}

fn write_private_file(path: &Path, bytes: &[u8]) -> Result<(), String> {
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(PRIVATE_FILE_MODE)
        .open(path)
        .map_err(|err| {
            eprintln!("yank: could not write a hand-off file: {err}");
            "Could not prepare the hand-off".to_string()
        })?;
    file.write_all(bytes).map_err(|err| {
        eprintln!("yank: could not write a hand-off file: {err}");
        "Could not prepare the hand-off".to_string()
    })
}

fn random_name() -> String {
    hex::encode(random_bytes::<ID_SIZE>())
}

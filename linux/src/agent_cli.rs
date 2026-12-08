// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! The coding agents the person already has on this computer: Claude Code and Codex. Yank runs their own command
//! line with their own sign-in and settings, and stores no key for them. A request starts the command directly,
//! never through a shell, with no tools, an empty folder to work in and a time limit.

use crate::config::Settings;
use std::collections::BTreeMap;
use std::os::unix::fs::DirBuilderExt;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;
use tokio::io::AsyncWriteExt;
use tokio::process::Command;

const SHELL_TIMEOUT: Duration = Duration::from_secs(10);
const REQUEST_TIMEOUT: Duration = Duration::from_secs(180);
const FALLBACK_SHELL: &str = "/bin/sh";
const PRIVATE_DIRECTORY_MODE: u32 = 0o700;
const ANSWER_FILE: &str = "answer.txt";
/// What the login shell is asked, one `name=value` per line.
const LOCATE_SCRIPT: &str = "printf 'PATH=%s\\n' \"$PATH\"\nprintf 'claude=%s\\n' \"$(command -v claude)\"\nprintf 'codex=%s\\n' \"$(command -v codex)\"";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AgentCli {
    ClaudeCode,
    Codex,
}

impl AgentCli {
    pub const ALL: [AgentCli; 2] = [Self::ClaudeCode, Self::Codex];

    pub fn title(self) -> &'static str {
        match self {
            Self::ClaudeCode => "Claude Code",
            Self::Codex => "Codex",
        }
    }

    /// The command's file name, which is also how the choice is stored.
    pub fn program(self) -> &'static str {
        match self {
            Self::ClaudeCode => "claude",
            Self::Codex => "codex",
        }
    }

    pub fn from_program(program: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|agent| agent.program() == program)
    }
}

/// Where the agents' commands are.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AgentLocation {
    pub search_path: String,
    pub executables: Vec<(AgentCli, PathBuf)>,
}

impl AgentLocation {
    pub fn executable(&self, agent: AgentCli) -> Option<&Path> {
        self.executables
            .iter()
            .find(|(candidate, _)| *candidate == agent)
            .map(|(_, path)| path.as_path())
    }
}

/// What was found before, if the commands are still there.
pub fn remembered(settings: &Settings) -> Option<AgentLocation> {
    if settings.agent_search_path.is_empty() {
        return None;
    }
    let executables = existing_executables(&settings.agent_executables);
    (!executables.is_empty()).then(|| AgentLocation {
        search_path: settings.agent_search_path.clone(),
        executables,
    })
}

/// Asks the login shell where the commands are. The caller remembers the answer in the settings.
pub async fn locate() -> Result<Option<AgentLocation>, String> {
    let shell = std::env::var("SHELL")
        .ok()
        .filter(|shell| Path::new(shell).is_absolute())
        .unwrap_or_else(|| FALLBACK_SHELL.to_string());
    let child = Command::new(&shell)
        .args(["-l", "-i", "-c", LOCATE_SCRIPT])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .map_err(|err| {
            eprintln!("yank: could not ask the login shell where the agents are: {err}");
            "Could not look for the agents".to_string()
        })?;
    let output = match tokio::time::timeout(SHELL_TIMEOUT, child.wait_with_output()).await {
        Ok(Ok(output)) => output,
        Ok(Err(err)) => {
            eprintln!("yank: the login shell did not answer: {err}");
            return Err("Could not look for the agents".to_string());
        }
        Err(_) => return Err("Could not look for the agents".to_string()),
    };
    let text = String::from_utf8_lossy(&output.stdout);
    let mut search_path = String::new();
    let mut found = BTreeMap::new();
    for line in text.lines() {
        let Some((key, value)) = line.split_once('=') else {
            continue;
        };
        if key == "PATH" {
            search_path = value.to_string();
        } else {
            found.insert(key.to_string(), value.to_string());
        }
    }
    let executables = existing_executables(&found);
    Ok((!executables.is_empty()).then_some(AgentLocation { search_path, executables }))
}

fn existing_executables(stored: &BTreeMap<String, String>) -> Vec<(AgentCli, PathBuf)> {
    AgentCli::ALL
        .into_iter()
        .filter_map(|agent| {
            let path = PathBuf::from(stored.get(agent.program())?);
            (path.is_absolute() && is_executable(&path)).then_some((agent, path))
        })
        .collect()
}

fn is_executable(path: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    path.metadata()
        .is_ok_and(|meta| meta.is_file() && meta.permissions().mode() & 0o111 != 0)
}

/// The agent the person chose, with where its command is. `None` when none was chosen or it is gone.
pub fn chosen(settings: &Settings) -> Option<(AgentCli, AgentLocation)> {
    let agent = AgentCli::from_program(&settings.ai_agent)?;
    let location = remembered(settings)?;
    location.executable(agent)?;
    Some((agent, location))
}

/// The settings that remember a location.
pub fn remember(settings: &mut Settings, location: &AgentLocation) {
    settings.agent_search_path = location.search_path.clone();
    settings.agent_executables = location
        .executables
        .iter()
        .map(|(agent, path)| (agent.program().to_string(), path.to_string_lossy().into_owned()))
        .collect();
}

/// Runs the agent for one request and returns its answer. `instructions` say what to do and `text` is the
/// content to read; the content goes in on standard input.
pub async fn ask(
    agent: AgentCli,
    location: &AgentLocation,
    instructions: &str,
    text: &str,
) -> Result<String, String> {
    let executable = location
        .executable(agent)
        .ok_or_else(|| format!("{} is not on this computer", agent.title()))?;
    let folder = std::env::temp_dir().join(format!("yank-agent-{}", hex::encode(crate::sync::crypto::random_bytes::<8>())));
    std::fs::DirBuilder::new()
        .mode(PRIVATE_DIRECTORY_MODE)
        .create(&folder)
        .map_err(|err| {
            eprintln!("yank: could not make a working folder for an agent: {err}");
            format!("Could not start {}", agent.title())
        })?;
    let result = run(agent, executable, &location.search_path, &folder, instructions, text).await;
    if let Err(err) = std::fs::remove_dir_all(&folder) {
        eprintln!("yank: could not remove an agent's working folder: {err}");
    }
    result
}

async fn run(
    agent: AgentCli,
    executable: &Path,
    search_path: &str,
    folder: &Path,
    instructions: &str,
    text: &str,
) -> Result<String, String> {
    let mut command = Command::new(executable);
    command.current_dir(folder).env("PATH", search_path);
    let input = match agent {
        AgentCli::ClaudeCode => {
            command.args([
                "-p",
                "--tools",
                "",
                "--strict-mcp-config",
                "--disallowedTools",
                "mcp__*",
                "--disable-slash-commands",
                "--no-session-persistence",
                "--output-format",
                "text",
                "--append-system-prompt",
                instructions,
            ]);
            text.to_string()
        }
        AgentCli::Codex => {
            command
                .args(["exec", "--sandbox", "read-only", "--skip-git-repo-check", "--ephemeral", "--cd"])
                .arg(folder)
                .arg("-o")
                .arg(folder.join(ANSWER_FILE))
                .arg("-");
            format!("{instructions}\n\n---\n\n{text}")
        }
    };
    let mut child = command
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .map_err(|err| {
            eprintln!("yank: could not start {}: {err}", agent.title());
            format!("Could not start {}", agent.title())
        })?;
    if let Some(mut stdin) = child.stdin.take() {
        stdin.write_all(input.as_bytes()).await.map_err(|err| {
            eprintln!("yank: could not send the request to {}: {err}", agent.title());
            format!("Could not ask {}", agent.title())
        })?;
    }
    let output = match tokio::time::timeout(REQUEST_TIMEOUT, child.wait_with_output()).await {
        Ok(Ok(output)) => output,
        Ok(Err(err)) => {
            eprintln!("yank: {} did not finish: {err}", agent.title());
            return Err(format!("{} could not answer", agent.title()));
        }
        Err(_) => return Err(format!("{} took too long", agent.title())),
    };
    if !output.status.success() {
        return Err(format!("{} could not answer. Check that it is signed in.", agent.title()));
    }
    let stdout = String::from_utf8_lossy(&output.stdout).into_owned();
    let answer = match agent {
        AgentCli::ClaudeCode => stdout,
        AgentCli::Codex => std::fs::read_to_string(folder.join(ANSWER_FILE)).unwrap_or(stdout),
    };
    if answer.trim().is_empty() {
        return Err(format!("{} returned no answer", agent.title()));
    }
    Ok(answer)
}

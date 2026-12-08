// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! The daily digest: a few things to come back to, the meeting to-dos still open, and the agent runs that ended
//! since yesterday. It is built on this computer from what has synced, never from a server.

use crate::sync::notices::{Notice, TYPE_KEEP_AWAKE};
use crate::sync::saved::{KIND_MEETING, KIND_NOTE, KIND_PAGE, SavedRecord};

const MILLIS_PER_DAY: i64 = 24 * 60 * 60 * 1000;
/// Things touched more recently than this are still in mind, so they are not brought back.
const RESURFACE_AFTER_DAYS: i64 = 3;
const MAX_RESURFACED: usize = 3;
const MAX_TODOS: usize = 5;
const MAX_RUNS: usize = 5;
/// The states of an agent run that the digest reports.
const ENDED_STATES: [&str; 3] = ["finished", "stalled", "failed"];

pub struct Resurfaced {
    pub id: String,
    pub title: String,
    pub kind: &'static str,
}

pub struct OpenTodo {
    pub meeting_id: String,
    pub meeting: String,
    pub text: String,
    pub owner: Option<String>,
}

pub struct AgentRun {
    pub title: String,
    pub body: String,
}

#[derive(Default)]
pub struct Digest {
    pub resurfaced: Vec<Resurfaced>,
    pub todos: Vec<OpenTodo>,
    pub runs: Vec<AgentRun>,
}

impl Digest {
    pub fn is_empty(&self) -> bool {
        self.resurfaced.is_empty() && self.todos.is_empty() && self.runs.is_empty()
    }

    /// One line for the notification.
    pub fn summary(&self) -> String {
        let mut parts = Vec::new();
        if !self.runs.is_empty() {
            parts.push(count(self.runs.len(), "agent run"));
        }
        if !self.todos.is_empty() {
            parts.push(count(self.todos.len(), "open to-do"));
        }
        if !self.resurfaced.is_empty() {
            parts.push(count(self.resurfaced.len(), "saved item to revisit"));
        }
        parts.join(", ")
    }
}

fn count(number: usize, noun: &str) -> String {
    if number == 1 { format!("1 {noun}") } else { format!("{number} {noun}s") }
}

/// Builds the digest. `saved` and `notices` are the live records; the same day gives the same saved items.
pub fn build(saved: &[SavedRecord], notices: &[Notice], now_ms: i64) -> Digest {
    let mut quiet: Vec<&SavedRecord> = saved
        .iter()
        .filter(|record| matches!(record.kind.as_str(), KIND_NOTE | KIND_PAGE))
        .filter(|record| now_ms - record.newest_change_ms() > RESURFACE_AFTER_DAYS * MILLIS_PER_DAY)
        .collect();
    quiet.sort_by_key(|record| record.newest_change_ms());
    let day = usize::try_from(now_ms / MILLIS_PER_DAY).unwrap_or(0);
    let resurfaced = (0..quiet.len().min(MAX_RESURFACED))
        .map(|offset| quiet[(day + offset) % quiet.len()])
        .map(|record| Resurfaced {
            id: record.id.clone(),
            title: record.name(),
            kind: if record.kind == KIND_PAGE { "page" } else { "note" },
        })
        .collect();

    let todos = saved
        .iter()
        .filter(|record| record.kind == KIND_MEETING)
        .flat_map(|record| {
            record.todos().into_iter().filter(|todo| !todo.done).map(|todo| OpenTodo {
                meeting_id: record.id.clone(),
                meeting: record.name(),
                text: todo.text,
                owner: todo.owner,
            })
        })
        .take(MAX_TODOS)
        .collect();

    let runs = notices
        .iter()
        .filter(|notice| notice.type_name == TYPE_KEEP_AWAKE && now_ms - notice.created_at_ms <= MILLIS_PER_DAY)
        .filter(|notice| {
            notice
                .detail
                .as_ref()
                .and_then(|detail| detail.get("state"))
                .and_then(|state| state.as_str())
                .is_some_and(|state| ENDED_STATES.contains(&state))
        })
        .filter_map(|notice| {
            Some(AgentRun {
                title: notice.title.clone()?,
                body: notice.body.clone().unwrap_or_default(),
            })
        })
        .take(MAX_RUNS)
        .collect();

    Digest { resurfaced, todos, runs }
}

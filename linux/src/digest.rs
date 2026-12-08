// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! The daily digest, the "This morning" rows at the top of the panel: the agent runs that ended since yesterday,
//! the meetings that still have open to-dos for you, and a few saved things to come back to. It is built on this
//! computer from what has synced, never from a server.

use crate::sync::notices::{Notice, TYPE_KEEP_AWAKE};
use crate::sync::saved::{KIND_MEETING, KIND_NOTE, KIND_PAGE, SavedRecord};

pub const MINUTES_PER_HOUR: i64 = 60;
const MILLIS_PER_DAY: i64 = 24 * 60 * 60 * 1000;
/// Things touched more recently than this are still in mind, so they are not brought back.
const RESURFACE_AFTER_DAYS: i64 = 3;
const MAX_RESURFACED: usize = 3;
const MAX_MEETINGS: usize = 3;
const MAX_RUNS: usize = 5;
const FINISHED: &str = "finished";
/// The states of an agent run that the digest reports.
const ENDED_STATES: [&str; 3] = [FINISHED, "stalled", "failed"];
/// A to-do owned by this name, or by no one, is for the person.
const OWNER_YOU: &str = "you";

/// A note or a page that has been quiet for a while, by the id of its Saved record.
pub struct Resurfaced {
    pub id: String,
}

/// A meeting with to-dos still open for the person.
pub struct MeetingTodos {
    pub meeting_id: String,
    /// The meeting's name, or `None` when it has none.
    pub meeting: Option<String>,
    pub open: usize,
    /// When the meeting started.
    pub at_ms: i64,
}

pub struct AgentRun {
    pub title: String,
    pub body: String,
    pub finished: bool,
    pub at_ms: i64,
}

#[derive(Default)]
pub struct Digest {
    pub resurfaced: Vec<Resurfaced>,
    pub meetings: Vec<MeetingTodos>,
    pub runs: Vec<AgentRun>,
}

impl Digest {
    pub fn is_empty(&self) -> bool {
        self.resurfaced.is_empty() && self.meetings.is_empty() && self.runs.is_empty()
    }

    /// One line for the notification.
    pub fn summary(&self) -> String {
        let mut parts = Vec::new();
        if !self.runs.is_empty() {
            parts.push(count(self.runs.len(), "agent run"));
        }
        if !self.meetings.is_empty() {
            parts.push(count(self.meetings.iter().map(|meeting| meeting.open).sum(), "open to-do"));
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
        .map(|record| Resurfaced { id: record.id.clone() })
        .collect();

    let mut meetings: Vec<&SavedRecord> = saved.iter().filter(|record| record.kind == KIND_MEETING).collect();
    meetings.sort_by_key(|record| std::cmp::Reverse(started_ms(record)));
    let meetings = meetings
        .into_iter()
        .filter_map(|record| {
            let open = record
                .todos()
                .iter()
                .filter(|todo| !todo.done && todo.owner.as_deref().is_none_or(|owner| owner.eq_ignore_ascii_case(OWNER_YOU)))
                .count();
            (open > 0).then(|| MeetingTodos {
                meeting_id: record.id.clone(),
                meeting: Some(record.name()).filter(|name| !name.is_empty()),
                open,
                at_ms: started_ms(record),
            })
        })
        .take(MAX_MEETINGS)
        .collect();

    let mut runs: Vec<AgentRun> = notices
        .iter()
        .filter(|notice| notice.type_name == TYPE_KEEP_AWAKE && now_ms - notice.created_at_ms <= MILLIS_PER_DAY)
        .filter_map(|notice| {
            let state = notice.detail.as_ref()?.get("state")?.as_str()?;
            ENDED_STATES.contains(&state).then(|| AgentRun {
                title: notice.title.clone().unwrap_or_default(),
                body: notice.body.clone().unwrap_or_default(),
                finished: state == FINISHED,
                at_ms: notice.created_at_ms,
            })
        })
        .filter(|run| !run.title.is_empty())
        .collect();
    runs.sort_by_key(|run| std::cmp::Reverse(run.at_ms));
    runs.truncate(MAX_RUNS);

    Digest { resurfaced, meetings, runs }
}

fn started_ms(record: &SavedRecord) -> i64 {
    record.started_at_ms().unwrap_or(record.created_at_ms)
}

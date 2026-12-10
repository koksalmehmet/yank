// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! The daily digest, the "This morning" rows at the top of the panel: the agent runs that ended since yesterday,
//! the meetings that still have open to-dos for you, and a few saved things to come back to. It is built on this
//! computer from what has synced, never from a server.

use crate::config::ResurfacedShown;
use crate::sync::notices::{Notice, TYPE_KEEP_AWAKE};
use crate::sync::saved::{KIND_FILE, KIND_MEETING, KIND_NOTE, KIND_PAGE, KIND_VOICE, SavedRecord};
use std::collections::{BTreeMap, HashSet};

pub const MINUTES_PER_HOUR: i64 = 60;
const MILLIS_PER_DAY: i64 = 24 * 60 * 60 * 1000;
/// A saved item that was never opened comes back once after this many days.
const DAY_STAGE_DAYS: i64 = 1;
/// And once more after this many.
const WEEK_STAGE_DAYS: i64 = 7;
const DAY_STAGE: u8 = 1;
const WEEK_STAGE: u8 = 2;
const MAX_RESURFACED: usize = 3;
/// A saved item is related to what was copied when its title shares this many words with it.
const SHARED_WORDS_FOR_RELATED: usize = 3;
/// Shorter words are too common to tell what two texts are about.
const MIN_WORD_CHARS: usize = 4;
/// The most of one copied text that is read for words and addresses.
const MAX_COPIED_CHARS: usize = 4096;
const WEB_ADDRESS_MARKER: &str = "://";
const ADDRESS_HOST_END: [char; 5] = ['/', '?', '#', ':', '@'];
const WWW_PREFIX: &str = "www.";
const MAX_MEETINGS: usize = 3;
const MAX_RUNS: usize = 5;
const FINISHED: &str = "finished";
/// The states of an agent run that the digest reports.
const ENDED_STATES: [&str; 3] = [FINISHED, "stalled", "failed"];
/// A to-do owned by this name, or by no one, is for the person.
const OWNER_YOU: &str = "you";

/// A saved item that comes back, by the id of its Saved record, and whether it comes back for what was copied today.
pub struct Resurfaced {
    pub id: String,
    pub related: bool,
    /// The step of coming back it is on: after a day, or after a week.
    pub stage: u8,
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

/// Builds the digest. `saved` and `notices` are the live records, and `copied_today` the text of what was copied
/// today; the same day gives the same saved items. `shown` is what the digest already brought back, and `today`
/// the current day.
pub fn build(
    saved: &[SavedRecord],
    notices: &[Notice],
    copied_today: &[String],
    now_ms: i64,
    shown: &BTreeMap<String, ResurfacedShown>,
    today: &str,
) -> Digest {
    let resurfaced = resurfaced(saved, copied_today, now_ms, shown, today);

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

/// The saved items to come back to: those never opened or put aside that are a day old and not yet brought back,
/// and those a week old and not yet brought back again, and those that share a link host or some title words with
/// what was copied today. Related ones come first.
fn resurfaced(
    saved: &[SavedRecord],
    copied_today: &[String],
    now_ms: i64,
    shown: &BTreeMap<String, ResurfacedShown>,
    today: &str,
) -> Vec<Resurfaced> {
    let copied_hosts: HashSet<String> = copied_today.iter().flat_map(|text| hosts_in(clipped(text))).collect();
    let copied_words: HashSet<String> = copied_today.iter().flat_map(|text| words_in(clipped(text))).collect();
    let mut candidates: Vec<(&SavedRecord, bool, u8)> = saved
        .iter()
        .filter(|record| can_resurface(record))
        .filter_map(|record| {
            let age_days = (now_ms - record.created_at_ms) / MILLIS_PER_DAY;
            if age_days < DAY_STAGE_DAYS {
                return None;
            }
            let stage = if age_days >= WEEK_STAGE_DAYS { WEEK_STAGE } else { DAY_STAGE };
            let related = is_related(record, &copied_hosts, &copied_words);
            let due = shown.get(&record.id).is_none_or(|seen| seen.stage < stage || seen.day == today);
            (related || due).then_some((record, related, stage))
        })
        .collect();
    candidates.sort_by_key(|(record, related, _)| (!*related, record.created_at_ms));
    candidates
        .into_iter()
        .take(MAX_RESURFACED)
        .map(|(record, related, stage)| Resurfaced { id: record.id.clone(), related, stage })
        .collect()
}

/// Whether the item can come back: a note, a page, a saved file or a voice memo that was never opened or put aside.
fn can_resurface(record: &SavedRecord) -> bool {
    let kind_comes_back = match record.kind.as_str() {
        KIND_NOTE | KIND_PAGE | KIND_VOICE => true,
        KIND_FILE => record.is_kept(),
        _ => false,
    };
    kind_comes_back && record.opened_at_ms().is_none() && record.dismissed_at_ms().is_none()
}

fn is_related(record: &SavedRecord, copied_hosts: &HashSet<String>, copied_words: &HashSet<String>) -> bool {
    let same_host = record
        .address()
        .and_then(|address| host_of(&address))
        .is_some_and(|host| copied_hosts.contains(&host));
    same_host || words_in(&record.name()).intersection(copied_words).count() >= SHARED_WORDS_FOR_RELATED
}

fn clipped(text: &str) -> &str {
    let end = text.char_indices().nth(MAX_COPIED_CHARS).map_or(text.len(), |(index, _)| index);
    &text[..end]
}

/// The distinct words of a text, in lower case.
fn words_in(text: &str) -> HashSet<String> {
    text.split(|character: char| !character.is_alphanumeric())
        .filter(|word| word.chars().count() >= MIN_WORD_CHARS)
        .map(str::to_lowercase)
        .collect()
}

/// The hosts of the web addresses in a text.
fn hosts_in(text: &str) -> Vec<String> {
    text.split_whitespace().filter_map(host_of).collect()
}

/// The host of a web address, without a leading "www.".
fn host_of(address: &str) -> Option<String> {
    let (scheme, rest) = address.split_once(WEB_ADDRESS_MARKER)?;
    if !scheme.eq_ignore_ascii_case("http") && !scheme.eq_ignore_ascii_case("https") {
        return None;
    }
    let end = rest.find(ADDRESS_HOST_END).unwrap_or(rest.len());
    let host = rest[..end].to_lowercase();
    let host = host.strip_prefix(WWW_PREFIX).unwrap_or(&host).to_string();
    (!host.is_empty()).then_some(host)
}

fn started_ms(record: &SavedRecord) -> i64 {
    record.started_at_ms().unwrap_or(record.created_at_ms)
}

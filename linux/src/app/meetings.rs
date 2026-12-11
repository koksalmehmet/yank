// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! Recording a meeting, keeping it in Saved with its transcript, and noticing a call that could be recorded.
//! The recording never starts by itself: a call only brings an offer.

use super::*;
use crate::agent_cli;
use crate::audio;
use crate::calendar;
use crate::library_ai::{self, MeetingNotes};
use crate::provider;
use crate::meeting::{self, Finished, Line, MILLIS_PER_SECOND, Session, Transcribing};
use crate::sync::crypto::random_bytes;
use crate::speech;
use crate::sync::saved::{
    DECISIONS, ENDED_AT, FILE_TRANSCRIPT, HAS_TRANSCRIPT, KIND_MEETING, MAX_NAME_CHARS, MAX_TRANSCRIPT_BYTES, SPEAKERS, SUMMARY, Speaker,
    SavedRecord, TODOS, Todo,
};
use icu_normalizer::ComposingNormalizerBorrowed;
use serde_json::Value;

const RECORDING_NOTIFICATION: &str = "recording";
const CALL_NOTIFICATION: &str = "call";
const STOP_ACTION: &str = "stop-meeting";
const RECORD_ACTION: &str = "record-meeting";
const CALL_CHECK_SECONDS: u32 = 10;
const NEEDS_RECORDER: &str = "Recording needs parec, from the pulseaudio-utils package";
const MEETING_DATE_FORMAT: &str = "%-d %b, %H:%M";
/// What a meeting that was cut short by quitting says when nothing of it was written down.
const NOT_TRANSCRIBED: &str = "Not transcribed";
/// A summary holds up to 64 KiB, and a character takes at most four bytes.
const MAX_SUMMARY_CHARS: usize = 16 * 1024;
const MAX_DECISIONS: usize = 200;
const MAX_TODOS: usize = 200;
const MEETING_DAY_FORMAT: &str = "%A %Y-%m-%d";
const DUE_YEAR_DIGITS: usize = 4;
const DUE_PART_DIGITS: usize = 2;
const MAX_DUE_DAYS_FROM_MEETING: i64 = 366;
const MAX_LINE_CHARS: usize = 1024;
/// What an agent writes for a to-do's owner when it has none, compared without regard to case.
const NO_OWNER_WORDS: [&str; 5] = ["nothing", "none", "no one", "nobody", "-"];
const TODO_ID_BYTES: usize = 8;

/// A meeting that is being recorded.
pub(super) struct ActiveMeeting {
    session: Session,
    id: String,
    started_ms: i64,
    /// The title of the calendar event the meeting started in, once it has been looked up.
    title: Option<String>,
}

/// What the live view shows of the meeting being recorded.
pub struct LiveMeeting {
    pub name: String,
    pub started_ms: i64,
    pub lines: Vec<Line>,
    pub status: Option<String>,
}

impl AppContext {
    /// Adds what the notifications press: record this call, stop this meeting. Run once at start.
    pub fn install_meeting_actions(&self) {
        let record = gio::SimpleAction::new(RECORD_ACTION, None);
        let ctx = self.clone();
        record.connect_activate(move |_, _| {
            if !ctx.is_recording_meeting() {
                ctx.toggle_meeting();
            }
        });
        self.app.add_action(&record);
        let stop = gio::SimpleAction::new(STOP_ACTION, None);
        let ctx = self.clone();
        stop.connect_activate(move |_, _| {
            if ctx.is_recording_meeting() {
                ctx.toggle_meeting();
            }
        });
        self.app.add_action(&stop);
    }

    /// Removes the audio of meetings that are gone, and starts looking for calls. Run once at start.
    pub fn start_meeting_services(&self) {
        // Audio is only removed when the list of meetings could be read: a failed read must not look like none.
        match self.storage.borrow().live_saved() {
            Ok(records) => {
                let live: Vec<String> = records
                    .into_iter()
                    .filter(|record| record.kind == KIND_MEETING)
                    .map(|record| record.id)
                    .collect();
                meeting::collect_recordings(&live);
            }
            Err(err) => eprintln!("yank: could not list the meetings to clean up recordings: {err}"),
        }
        let ctx = self.clone();
        let offered = Rc::new(Cell::new(false));
        glib::timeout_add_seconds_local(CALL_CHECK_SECONDS, move || {
            if ctx.is_recording_meeting() || !ctx.can_record_meeting() {
                offered.set(false);
                return glib::ControlFlow::Continue;
            }
            let ctx = ctx.clone();
            let offered = offered.clone();
            ctx.clone().run_background(
                async { tokio::task::spawn_blocking(meeting::call_in_progress).await.unwrap_or(false) },
                move |on_call| {
                    if on_call && !offered.get() {
                        ctx.offer_to_record_call();
                    }
                    offered.set(on_call);
                },
            );
            glib::ControlFlow::Continue
        });
    }

    fn can_record_meeting(&self) -> bool {
        audio::is_available() && (self.speech_provider().is_some() || self.speech_model().file.is_downloaded())
    }

    fn speech_model(&self) -> &'static speech::SpeechModel {
        speech::model_by_id(self.storage.borrow().synced_fields().speech_model().as_deref())
    }

    fn offer_to_record_call(&self) {
        let note = gio::Notification::new("Yank");
        note.set_body(Some("A call is using the microphone."));
        note.add_button("Record it", &format!("app.{RECORD_ACTION}"));
        self.app.send_notification(Some(CALL_NOTIFICATION), &note);
    }

    pub fn is_recording_meeting(&self) -> bool {
        self.speech.borrow().meeting.is_some()
    }

    /// The meeting being recorded and what has been said in it, or `None` when none is.
    pub fn live_meeting(&self) -> Option<LiveMeeting> {
        let state = self.speech.borrow();
        let active = state.meeting.as_ref()?;
        let lines = active.session.live.lock().map(|lines| lines.clone()).unwrap_or_default();
        let name = active
            .title
            .clone()
            .unwrap_or_else(|| meeting_name(active.started_ms));
        let status = active.session.status.lock().map(|status| status.clone()).unwrap_or_default();
        Some(LiveMeeting { name, started_ms: active.started_ms, lines, status })
    }

    /// The Record a meeting command: starts a meeting, or ends the one that is being recorded.
    pub fn toggle_meeting(&self) {
        if self.is_recording_meeting() {
            self.stop_meeting();
        } else {
            self.start_meeting();
        }
    }

    fn start_meeting(&self) {
        if !audio::is_available() {
            self.tell(NEEDS_RECORDER);
            return;
        }
        let fields = self.storage.borrow().synced_fields();
        let model = speech::model_by_id(fields.speech_model().as_deref());
        let mut provider = self.speech_provider();
        let key_pending = provider.is_some() && provider::key_pending();
        if key_pending {
            if !model.file.is_downloaded() {
                self.tell(provider::KEY_NOT_LOADED);
                return;
            }
            provider = None;
        }
        if provider.is_none() && !model.file.is_downloaded() {
            self.offer_model_download();
            return;
        }
        let id = Self::new_saved_id();
        let transcribing = Transcribing {
            model,
            language: fields.speech_language(),
            vocabulary: fields.vocabulary(),
            provider,
        };
        let session = match Session::start(&id, transcribing) {
            Ok(session) => session,
            Err(message) => {
                self.tell(&message);
                return;
            }
        };
        if key_pending && speech::take_fallback_notice() {
            *session.status.lock().unwrap_or_else(std::sync::PoisonError::into_inner) =
                Some(meeting::PROVIDER_FELL_BACK_STATUS.to_string());
        }
        let started_ms = now_millis();
        self.speech.borrow_mut().meeting = Some(ActiveMeeting {
            session,
            id: id.clone(),
            started_ms,
            title: None,
        });
        let ctx = self.clone();
        self.run_background(calendar::event_title_at(started_ms), move |title| ctx.note_meeting_title(&id, title));
        self.app.withdraw_notification(CALL_NOTIFICATION);
        let note = gio::Notification::new("Yank is recording");
        note.set_body(Some("Your microphone and the sound of this computer are being recorded."));
        note.set_priority(gio::NotificationPriority::Urgent);
        note.add_button("Stop", &format!("app.{STOP_ACTION}"));
        self.app.send_notification(Some(RECORDING_NOTIFICATION), &note);
        if let Some(panel) = self.panel.borrow().as_ref() {
            panel.open_live_meeting();
        }
    }

    /// Remembers the calendar event's title for the meeting being recorded, so that the live view and the saved
    /// meeting carry the same name.
    fn note_meeting_title(&self, id: &str, title: Option<String>) {
        if let Some(active) = self.speech.borrow_mut().meeting.as_mut()
            && active.id == id
        {
            active.title = title.map(|title| title.chars().take(MAX_NAME_CHARS).collect());
        }
    }

    fn stop_meeting(&self) {
        let Some(active) = self.speech.borrow_mut().meeting.take() else {
            return;
        };
        self.app.withdraw_notification(RECORDING_NOTIFICATION);
        self.tell("Writing down the meeting");
        let ActiveMeeting { session, id, started_ms, title: known_title } = active;
        let ctx = self.clone();
        self.run_background(
            async move {
                let title = match known_title {
                    Some(title) => Some(title),
                    None => calendar::event_title_at(started_ms).await,
                };
                let work = tokio::task::spawn_blocking(move || {
                    let Finished { lines, dir } = session.stop();
                    meeting::tell_speakers_apart(&dir, lines)
                })
                .await;
                (title, work)
            },
            move |(title, outcome)| match outcome {
                Ok((lines, speakers)) => ctx.keep_meeting(id, started_ms, title, lines, speakers, false),
                Err(err) => {
                    eprintln!("yank: the meeting could not be finished: {err}");
                    ctx.tell("Could not finish the meeting");
                }
            },
        );
    }

    /// Makes the signals that end a session or stop the program quit the app the normal way, so that a meeting
    /// being recorded is kept. Run once at start.
    pub fn quit_when_told_to_stop(&self) {
        let (tx, mut rx) = tokio::sync::oneshot::channel::<()>();
        self.runtime.spawn(async move {
            match first_stop_signal().await {
                Ok(()) => {
                    // The receiver is gone only when the app has already quit.
                    let _ = tx.send(());
                }
                Err(error) => eprintln!("yank: could not watch for stop signals: {error}"),
            }
        });
        let ctx = self.clone();
        glib::spawn_future_local(async move {
            if (&mut rx).await.is_ok() {
                ctx.quit_application();
            }
        });
    }

    /// Keeps a meeting that is still being recorded when the app quits: the audio files are finished and what was
    /// written down so far is saved, or the meeting is marked "Not transcribed". Run before the app quits.
    pub fn keep_meeting_at_quit(&self) {
        let Some(active) = self.speech.borrow_mut().meeting.take() else {
            return;
        };
        self.app.withdraw_notification(RECORDING_NOTIFICATION);
        let ActiveMeeting { session, id, started_ms, title } = active;
        let Finished { lines, .. } = session.stop_for_quit();
        self.keep_meeting(id, started_ms, title, lines, Vec::new(), true);
    }

    /// Saves a finished meeting. `cut_short` is for one that quitting ended before it was written down.
    fn keep_meeting(
        &self,
        id: String,
        started_ms: i64,
        title: Option<String>,
        lines: Vec<Line>,
        speaker_ids: Vec<String>,
        cut_short: bool,
    ) {
        let now = now_millis();
        let (origin, device) = self.saved_device();
        let name = title.map_or_else(|| meeting_name(started_ms), |title| title.chars().take(MAX_NAME_CHARS).collect());
        let mut record = SavedRecord::meeting(id, &name, started_ms, now, Some(&origin), Some(&device));
        record.set(ENDED_AT, Value::from(now), now);
        let mut speakers = vec![Speaker {
            id: meeting::YOU.to_string(),
            name: meeting::default_label(meeting::YOU),
        }];
        // Lines the speaker labels did not reach stay with "them", who then needs a name of their own.
        if speaker_ids.is_empty() || lines.iter().any(|line| line.speaker == meeting::THEM) {
            speakers.push(Speaker {
                id: meeting::THEM.to_string(),
                name: meeting::default_label(meeting::THEM),
            });
        }
        let room = meeting::MAX_SPEAKERS - speakers.len();
        speakers.extend(speaker_ids.iter().take(room).map(|speaker| Speaker {
            id: speaker.clone(),
            name: format!("Speaker {}", speaker.trim_start_matches('S')),
        }));
        record.set(SPEAKERS, serde_json::to_value(&speakers).unwrap_or_default(), now);
        if cut_short && lines.is_empty() {
            record.set(SUMMARY, Value::from(NOT_TRANSCRIBED), now);
        }
        let transcript = if lines.is_empty() {
            None
        } else {
            match meeting::transcript_json(&lines) {
                Ok(bytes) if bytes.len() as u64 <= MAX_TRANSCRIPT_BYTES => Some(bytes),
                Ok(_) => None,
                Err(err) => {
                    eprintln!("yank: could not write the transcript: {err}");
                    None
                }
            }
        };
        let kept = match transcript {
            Some(bytes) => match self.storage.borrow().write_saved_blob(&bytes) {
                Ok(file) => {
                    record.set(HAS_TRANSCRIPT, Value::Bool(true), now);
                    self.storage.borrow().save_record_with_blob(&record, FILE_TRANSCRIPT, file)
                }
                Err(err) => {
                    eprintln!("yank: could not keep the transcript: {err}");
                    self.storage.borrow().save_record(&record)
                }
            },
            None => self.storage.borrow().save_record(&record),
        };
        match kept {
            Ok(()) => {
                self.saved_changed();
                self.tell("Meeting saved");
            }
            Err(err) => {
                eprintln!("yank: could not keep a meeting: {err}");
                self.tell("Could not save the meeting");
            }
        }
    }

    /// Who said what in a meeting, in order.
    pub fn meeting_lines(&self, id: &str) -> Vec<Line> {
        match self.storage.borrow().saved_file(id, FILE_TRANSCRIPT) {
            Ok(Some(bytes)) => meeting::parse_transcript(&bytes),
            Ok(None) => Vec::new(),
            Err(err) => {
                eprintln!("yank: could not read a transcript: {err}");
                Vec::new()
            }
        }
    }

    /// Who said what in a meeting, in order, each line with its speaker's name.
    pub fn named_meeting_lines(&self, id: &str) -> Vec<(String, Line)> {
        let Some(stored) = self.saved_record(id) else {
            return Vec::new();
        };
        let speakers = stored.record.speakers();
        self.meeting_lines(id)
            .into_iter()
            .map(|line| (name_of(&speakers, &line.speaker), line))
            .collect()
    }

    /// What was said in a meeting, one turn to a line, with the speakers' names.
    pub fn meeting_transcript(&self, id: &str) -> String {
        let Some(stored) = self.saved_record(id) else {
            return String::new();
        };
        let speakers = stored.record.speakers();
        meeting::transcript_text(&self.meeting_lines(id), &|speaker| name_of(&speakers, speaker))
    }

    /// Deletes the audio of a meeting from this computer. The transcript and the notes stay.
    pub fn delete_meeting_audio(&self, id: &str) {
        match meeting::delete_recording(id) {
            Ok(()) => self.tell("Recording deleted"),
            Err(err) => {
                eprintln!("yank: could not delete a recording: {err}");
                self.tell("Could not delete the recording");
            }
        }
    }

    /// Ticks a to-do of a meeting off, or back on.
    pub fn set_todo_done(&self, id: &str, todo_id: &str, done: bool) {
        let Some(mut stored) = self.saved_record(id) else {
            return;
        };
        if stored.record.set_todo_done(todo_id, done, now_millis()) {
            self.keep_saved_record(&stored.record);
        }
    }

    /// Asks the chosen agent for the notes of a meeting. Only the person's own action calls this.
    pub fn write_meeting_notes<F: FnOnce(Result<(), String>) + 'static>(&self, id: &str, on_done: F) {
        let Some((agent, location)) = agent_cli::chosen(&self.settings.borrow()) else {
            on_done(Err("Choose your agent in Settings first".to_string()));
            return;
        };
        let Some(stored) = self.saved_record(id) else {
            on_done(Err("That meeting is gone".to_string()));
            return;
        };
        let transcript = self.meeting_transcript(id);
        let name = stored.record.name();
        let started_ms = stored.record.meeting_began_ms();
        let took_place = glib::DateTime::from_unix_local(started_ms / MILLIS_PER_SECOND)
            .ok()
            .and_then(|day| day.format(MEETING_DAY_FORMAT).ok())
            .map(|day| day.to_string())
            .unwrap_or_default();
        let ctx = self.clone();
        let id = id.to_string();
        self.run_background(
            async move { library_ai::meeting_notes(agent, &location, &name, &transcript, &took_place).await },
            move |outcome| match outcome {
                Ok(notes) => {
                    ctx.keep_notes(&id, notes);
                    on_done(Ok(()));
                }
                Err(message) => on_done(Err(message)),
            },
        );
    }

    fn keep_notes(&self, id: &str, notes: MeetingNotes) {
        let Some(mut stored) = self.saved_record(id) else {
            return;
        };
        let now = now_millis();
        let summary: String = notes.summary.chars().take(MAX_SUMMARY_CHARS).collect();
        let decisions: Vec<String> = notes
            .decisions
            .into_iter()
            .map(|decision| decision.chars().take(MAX_LINE_CHARS).collect())
            .take(MAX_DECISIONS)
            .collect();
        let started_ms = stored.record.meeting_began_ms();
        let todos: Vec<Todo> = notes
            .todos
            .into_iter()
            .take(MAX_TODOS)
            .map(|todo| Todo {
                id: hex::encode(random_bytes::<TODO_ID_BYTES>()),
                text: todo.text.chars().take(MAX_LINE_CHARS).collect(),
                done: false,
                owner: todo.owner.filter(|owner| has_owner(owner)).map(|owner| owner.trim().to_string()),
                due: todo.due.as_deref().and_then(|due| due_millis(due, started_ms)),
            })
            .collect();
        let todos = carry_over(todos, stored.record.todos());
        stored.record.set(SUMMARY, Value::from(summary), now);
        stored.record.set(DECISIONS, serde_json::to_value(&decisions).unwrap_or_default(), now);
        stored.record.set(TODOS, serde_json::to_value(&todos).unwrap_or_default(), now);
        self.keep_saved_record(&stored.record);
    }
}

/// To-dos from freshly written notes, where one that says the same as an existing to-do (compared trimmed, in one Unicode
/// form and ignoring case) keeps that to-do's id and done mark, so a ticked to-do does not come back unticked.
fn carry_over(fresh: Vec<Todo>, existing: Vec<Todo>) -> Vec<Todo> {
    let mut unmatched = existing;
    fresh
        .into_iter()
        .map(|mut todo| {
            let words = sameness(&todo.text);
            if let Some(index) = unmatched.iter().position(|old| sameness(&old.text) == words) {
                let old = unmatched.remove(index);
                todo.id = old.id;
                todo.done = old.done;
            }
            todo
        })
        .collect()
}

fn sameness(text: &str) -> String {
    ComposingNormalizerBorrowed::new_nfc().normalize(text.trim()).to_lowercase()
}

/// A due day the agent wrote as YYYY-MM-DD, in milliseconds since 1970 at 12:00 local time. `None` when it is not a
/// date, or is more than a year from the meeting.
fn due_millis(due: &str, started_ms: i64) -> Option<i64> {
    let [year, month, day] = <[&str; 3]>::try_from(due.trim().split('-').collect::<Vec<_>>()).ok()?;
    let well_formed = [(year, DUE_YEAR_DIGITS), (month, DUE_PART_DIGITS), (day, DUE_PART_DIGITS)]
        .iter()
        .all(|(part, digits)| part.len() == *digits && part.bytes().all(|byte| byte.is_ascii_digit()));
    if !well_formed {
        return None;
    }
    let due_ms = meeting::local_noon(year.parse().ok()?, month.parse().ok()?, day.parse().ok()?)?;
    let days = meeting::days_after_meeting(started_ms, due_ms)?;
    (days.abs() <= MAX_DUE_DAYS_FROM_MEETING).then_some(due_ms)
}

/// Whether an owner as the agent wrote it names someone, and is not empty or a way of saying no one.
fn has_owner(owner: &str) -> bool {
    let owner = owner.trim();
    !owner.is_empty() && !NO_OWNER_WORDS.iter().any(|word| owner.eq_ignore_ascii_case(word))
}

fn name_of(speakers: &[Speaker], id: &str) -> String {
    speakers
        .iter()
        .find(|speaker| speaker.id == id)
        .map_or_else(|| id.to_string(), |speaker| speaker.name.clone())
}

fn meeting_name(started_ms: i64) -> String {
    glib::DateTime::from_unix_local(started_ms / 1000)
        .ok()
        .and_then(|time| time.format(MEETING_DATE_FORMAT).ok())
        .map_or_else(|| "Meeting".to_string(), |time| format!("Meeting {time}"))
}

/// Waits for the first of the signals that end a session or stop the program: SIGTERM, SIGHUP or SIGINT.
async fn first_stop_signal() -> std::io::Result<()> {
    use tokio::signal::unix::{SignalKind, signal};
    let mut terminate = signal(SignalKind::terminate())?;
    let mut hang_up = signal(SignalKind::hangup())?;
    let mut interrupt = signal(SignalKind::interrupt())?;
    tokio::select! {
        _ = terminate.recv() => {}
        _ = hang_up.recv() => {}
        _ = interrupt.recv() => {}
    }
    Ok(())
}

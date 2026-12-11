// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! Recording a meeting: the microphone is "You" and the sound the computer plays is "Them". Both go to files that
//! stay on this computer, and are turned into a transcript while the meeting runs.

use crate::audio::{self, Recording, SAMPLE_RATE, Source, WavWriter};
use crate::config::{data_dir, ensure_private_dir};
use crate::provider::Provider;
use crate::speech;
use crate::sync::fields::VocabularyEntry;
use gtk4::glib;
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::Duration;
use transcribe_cpp::{DiarizeOptions, Model};

pub const YOU: &str = "you";
pub const THEM: &str = "them";
/// The most speakers one meeting record names, "you" and "them" among them.
pub const MAX_SPEAKERS: usize = 16;
const MEETINGS_DIRECTORY: &str = "meetings";
const YOU_FILE: &str = "you.wav";
const THEM_FILE: &str = "them.wav";
pub const MILLIS_PER_SECOND: i64 = 1000;
const SAMPLES_PER_MILLI: i64 = SAMPLE_RATE as i64 / MILLIS_PER_SECOND;
const SAMPLES_PER_SECOND: usize = SAMPLE_RATE as usize;
/// A pause is looked for once this much audio waits, and a cut is forced at the longer one.
const MIN_CHUNK_SECONDS: usize = 6;
const MAX_CHUNK_SECONDS: usize = 20;
/// The last stretch of a chunk that must be quiet for it to count as a pause.
const PAUSE_SECONDS_TENTH: usize = 6;
/// The loudness under which audio is silence and not worth transcribing.
const SILENCE_RMS: f32 = 0.004;
/// What the live view says when the meeting's speech is written by this computer because the provider failed.
pub const PROVIDER_FELL_BACK_STATUS: &str =
    "Your provider could not be used, so this computer's speech model is writing the text";
const WORKER_TICK: Duration = Duration::from_secs(1);
/// What is left at the end is transcribed when it is at least this long.
const MIN_FINAL_SECONDS_TENTH: usize = 5;
/// A longer meeting is not told apart by speaker: the audio is too much to hold in memory at once.
const MAX_DIARIZE_MINUTES: usize = 90;

/// A day of the week as "Thu", and a day as "4 Dec", in the formats of `format_local`.
pub const WEEKDAY: &str = "%a";
pub const DAY_AND_MONTH: &str = "%-d %b";

/// A moment, in milliseconds since 1970, written in local time in a `glib::DateTime` format. Empty when it cannot be.
pub fn format_local(at_ms: i64, format: &str) -> String {
    glib::DateTime::from_unix_local(at_ms / MILLIS_PER_SECOND)
        .ok()
        .and_then(|time| time.format(format).ok())
        .map(|text| text.to_string())
        .unwrap_or_default()
}

/// The hour a due day is stored at, so that no time zone moves it to another day.
const DUE_HOUR: i32 = 12;
const MILLIS_PER_DAY: i64 = 86_400_000;

/// 12:00 local time on a day, in milliseconds since 1970 as sync dates are. `None` when there is no such day.
pub fn local_noon(year: i32, month: i32, day: i32) -> Option<i64> {
    glib::DateTime::new(&glib::TimeZone::local(), year, month, day, DUE_HOUR, 0, 0.0)
        .ok()
        .map(|noon| noon.to_unix().saturating_mul(MILLIS_PER_SECOND))
}

/// How many days after the day of a meeting a due day falls, negative when it is before. `due_ms` is a due day
/// as stored, in milliseconds. `None` when the meeting's day cannot be read.
pub fn days_after_meeting(meeting_start_ms: i64, due_ms: i64) -> Option<i64> {
    let (year, month, day) = glib::DateTime::from_unix_local(meeting_start_ms / MILLIS_PER_SECOND).ok()?.ymd();
    let meeting_noon = local_noon(year, month, day)?;
    Some((due_ms - meeting_noon + MILLIS_PER_DAY / 2).div_euclid(MILLIS_PER_DAY))
}

/// What a speaker is called before anyone has named them.
pub fn default_label(id: &str) -> String {
    match id {
        YOU => "You".to_string(),
        THEM => "Them".to_string(),
        other => other.to_string(),
    }
}

/// One thing said, in the form the `transcript` file holds it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Line {
    pub speaker: String,
    /// Milliseconds from the start of the meeting.
    pub start: i64,
    pub end: i64,
    pub text: String,
}

#[derive(Serialize, Deserialize)]
struct TranscriptFile {
    segments: Vec<Line>,
}

pub fn transcript_json(lines: &[Line]) -> Result<Vec<u8>, serde_json::Error> {
    serde_json::to_vec(&TranscriptFile { segments: lines.to_vec() })
}

pub fn parse_transcript(bytes: &[u8]) -> Vec<Line> {
    serde_json::from_slice::<TranscriptFile>(bytes).map(|file| file.segments).unwrap_or_default()
}

/// Who said what, one line each, as the agent and the viewer read it.
pub fn transcript_text(lines: &[Line], names: &dyn Fn(&str) -> String) -> String {
    lines
        .iter()
        .map(|line| format!("{}: {}", names(&line.speaker), line.text))
        .collect::<Vec<_>>()
        .join("\n")
}

/// The folder of one meeting's audio.
pub fn recording_dir(id: &str) -> PathBuf {
    data_dir().join(MEETINGS_DIRECTORY).join(id)
}

/// Removes the audio of meetings that are not in `live_ids` any more.
pub fn collect_recordings(live_ids: &[String]) {
    let root = data_dir().join(MEETINGS_DIRECTORY);
    let Ok(entries) = std::fs::read_dir(&root) else {
        return;
    };
    for entry in entries.filter_map(Result::ok) {
        let name = entry.file_name().to_string_lossy().into_owned();
        if !live_ids.contains(&name)
            && let Err(err) = std::fs::remove_dir_all(entry.path())
        {
            eprintln!("yank: could not remove the audio of a deleted meeting: {err}");
        }
    }
}

/// Whether this computer still has the audio of the meeting.
pub fn has_recording(id: &str) -> bool {
    let dir = recording_dir(id);
    dir.join(YOU_FILE).is_file() || dir.join(THEM_FILE).is_file()
}

/// Deletes the audio of one meeting. The transcript and the notes stay.
pub fn delete_recording(id: &str) -> std::io::Result<()> {
    match std::fs::remove_dir_all(recording_dir(id)) {
        Err(err) if err.kind() != std::io::ErrorKind::NotFound => Err(err),
        _ => Ok(()),
    }
}

/// What the speech engine needs for each chunk.
#[derive(Clone)]
pub struct Transcribing {
    pub model: &'static speech::SpeechModel,
    pub language: Option<String>,
    pub vocabulary: Vec<VocabularyEntry>,
    pub provider: Option<Provider>,
}

struct Channel {
    speaker: &'static str,
    buffer: Vec<f32>,
    /// Samples already cut from the front of the buffer.
    cut: usize,
    wav: Option<WavWriter>,
}

impl Channel {
    /// The next stretch that is ready to be transcribed, with where it starts. At the end, whatever is left.
    fn take_chunk(&mut self, last: bool) -> Option<(usize, Vec<f32>)> {
        let len = self.buffer.len();
        let cut = if last {
            (len >= SAMPLES_PER_SECOND * MIN_FINAL_SECONDS_TENTH / 10).then_some(len)?
        } else if len >= SAMPLES_PER_SECOND * MAX_CHUNK_SECONDS {
            SAMPLES_PER_SECOND * MAX_CHUNK_SECONDS
        } else if len >= SAMPLES_PER_SECOND * MIN_CHUNK_SECONDS
            && rms(&self.buffer[len - SAMPLES_PER_SECOND * PAUSE_SECONDS_TENTH / 10..]) < SILENCE_RMS
        {
            len
        } else {
            return None;
        };
        let chunk: Vec<f32> = self.buffer.drain(..cut).collect();
        let start = self.cut;
        self.cut += cut;
        Some((start, chunk))
    }
}

fn rms(samples: &[f32]) -> f32 {
    if samples.is_empty() {
        return 0.0;
    }
    (samples.iter().map(|sample| sample * sample).sum::<f32>() / samples.len() as f32).sqrt()
}

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// A meeting being recorded.
pub struct Session {
    recordings: Vec<Recording>,
    channels: Vec<Arc<Mutex<Channel>>>,
    stopping: Arc<AtomicBool>,
    /// Set when the app quits: the worker stops at once and does not write down what is left.
    abandoned: Arc<AtomicBool>,
    worker: Option<JoinHandle<()>>,
    /// What has been said so far. The worker adds to it while the meeting runs.
    pub live: Arc<Mutex<Vec<Line>>>,
    /// A line the live view shows next to the transcript, such as that the provider could not be used.
    pub status: Arc<Mutex<Option<String>>>,
    dir: PathBuf,
}

/// A meeting that has ended.
pub struct Finished {
    pub lines: Vec<Line>,
    pub dir: PathBuf,
}

impl Session {
    pub fn start(id: &str, transcribing: Transcribing) -> Result<Self, String> {
        let dir = recording_dir(id);
        ensure_private_dir(&dir).map_err(|err| {
            eprintln!("yank: could not prepare the folder for a recording: {err}");
            "Could not prepare the recording".to_string()
        })?;
        let mut channels = Vec::new();
        let mut recordings = Vec::new();
        for (speaker, source, file) in [(YOU, Source::Microphone, YOU_FILE), (THEM, Source::SystemSound, THEM_FILE)] {
            let wav = WavWriter::create(&dir.join(file)).map_err(|err| {
                eprintln!("yank: could not start a recording file: {err}");
                "Could not prepare the recording".to_string()
            })?;
            let channel = Arc::new(Mutex::new(Channel {
                speaker,
                buffer: Vec::new(),
                cut: 0,
                wav: Some(wav),
            }));
            let sink = channel.clone();
            let recording = Recording::start(source, move |samples| {
                let mut channel = lock(&sink);
                if let Some(wav) = channel.wav.as_mut()
                    && let Err(err) = wav.write(samples)
                {
                    eprintln!("yank: could not write the recording: {err}");
                    channel.wav = None;
                }
                channel.buffer.extend_from_slice(samples);
            });
            match recording {
                Ok(recording) => recordings.push(recording),
                Err(message) => {
                    for started in recordings {
                        started.stop();
                    }
                    return Err(message);
                }
            }
            channels.push(channel);
        }
        let stopping = Arc::new(AtomicBool::new(false));
        let abandoned = Arc::new(AtomicBool::new(false));
        let live = Arc::new(Mutex::new(Vec::new()));
        let status = Arc::new(Mutex::new(None));
        let worker = {
            let channels = channels.clone();
            let stopping = stopping.clone();
            let abandoned = abandoned.clone();
            let live = live.clone();
            let status = status.clone();
            std::thread::Builder::new()
                .name("yank-meeting".to_string())
                .spawn(move || transcribe_while_recording(&channels, &stopping, &abandoned, &live, &status, &transcribing))
                .map_err(|err| {
                    eprintln!("yank: could not start the meeting worker: {err}");
                    "Could not start the recording".to_string()
                })?
        };
        Ok(Self {
            recordings,
            channels,
            stopping,
            abandoned,
            worker: Some(worker),
            live,
            status,
            dir,
        })
    }

    /// Ends the meeting and waits for the last of it to be transcribed.
    pub fn stop(mut self) -> Finished {
        for recording in self.recordings.drain(..) {
            recording.stop();
        }
        self.stopping.store(true, Ordering::SeqCst);
        if let Some(worker) = self.worker.take()
            && worker.join().is_err()
        {
            eprintln!("yank: the meeting worker failed");
        }
        self.finish_files();
        self.finished()
    }

    /// Ends the meeting because the app is quitting: the audio files are finished at once, and only what was
    /// written down so far is returned. The stretch being transcribed is not waited for.
    pub fn stop_for_quit(mut self) -> Finished {
        self.abandoned.store(true, Ordering::SeqCst);
        for recording in self.recordings.drain(..) {
            recording.stop();
        }
        self.finish_files();
        self.finished()
    }

    fn finish_files(&self) {
        for channel in &self.channels {
            if let Some(wav) = lock(channel).wav.take()
                && let Err(err) = wav.finish()
            {
                eprintln!("yank: could not finish a recording file: {err}");
            }
        }
    }

    fn finished(&self) -> Finished {
        let mut lines = lock(&self.live).clone();
        lines.sort_by_key(|line| line.start);
        Finished { lines, dir: self.dir.clone() }
    }
}

fn transcribe_while_recording(
    channels: &[Arc<Mutex<Channel>>],
    stopping: &AtomicBool,
    abandoned: &AtomicBool,
    live: &Mutex<Vec<Line>>,
    status: &Mutex<Option<String>>,
    transcribing: &Transcribing,
) {
    loop {
        std::thread::sleep(WORKER_TICK);
        if abandoned.load(Ordering::SeqCst) {
            return;
        }
        let last = stopping.load(Ordering::SeqCst);
        for channel in channels {
            loop {
                let (speaker, chunk) = {
                    let mut channel = lock(channel);
                    (channel.speaker, channel.take_chunk(last))
                };
                let Some((start, samples)) = chunk else {
                    break;
                };
                if abandoned.load(Ordering::SeqCst) {
                    return;
                }
                if rms(&samples) < SILENCE_RMS {
                    continue;
                }
                let request = speech::Request {
                    model: transcribing.model,
                    language: transcribing.language.as_deref(),
                    vocabulary: &transcribing.vocabulary,
                    provider: transcribing.provider.as_ref(),
                };
                match speech::transcribe_preferring_provider(&request, &samples) {
                    Ok(heard) if !heard.text.is_empty() => {
                        if heard.fell_back && speech::take_fallback_notice() {
                            *lock(status) = Some(PROVIDER_FELL_BACK_STATUS.to_string());
                        }
                        let text = heard.text;
                        let start_ms = start as i64 / SAMPLES_PER_MILLI;
                        lock(live).push(Line {
                            speaker: speaker.to_string(),
                            start: start_ms,
                            end: start_ms + samples.len() as i64 / SAMPLES_PER_MILLI,
                            text,
                        });
                    }
                    Ok(_) => {}
                    Err(message) => eprintln!("yank: a stretch of the meeting was not transcribed: {message}"),
                }
            }
        }
        if last {
            return;
        }
    }
}

/// Who is "them": gives each voice in the other side's audio its own label, when the diarization model is here.
/// Returns the lines relabelled as `S1`, `S2`, and the labels used. The lines are returned unchanged when that is
/// not possible.
pub fn tell_speakers_apart(dir: &Path, lines: Vec<Line>) -> (Vec<Line>, Vec<String>) {
    match turns(dir) {
        Ok(turns) if !turns.is_empty() => relabel(lines, &turns),
        Ok(_) => (lines, Vec::new()),
        Err(message) => {
            eprintln!("yank: speakers were not told apart: {message}");
            (lines, Vec::new())
        }
    }
}

struct Turn {
    start: i64,
    end: i64,
    speaker: i32,
}

fn turns(dir: &Path) -> Result<Vec<Turn>, String> {
    if !speech::diarizer().is_downloaded() {
        return Ok(Vec::new());
    }
    let pcm = audio::read_wav(&dir.join(THEM_FILE)).map_err(|err| err.to_string())?;
    if pcm.len() > SAMPLES_PER_SECOND * 60 * MAX_DIARIZE_MINUTES {
        return Ok(Vec::new());
    }
    let model = Model::load(speech::diarizer().path()).map_err(|err| err.to_string())?;
    let mut session = model.diarize_session().map_err(|err| err.to_string())?;
    let found = session.run(&pcm, &DiarizeOptions::default()).map_err(|err| err.to_string())?;
    Ok(found
        .into_iter()
        .map(|turn| Turn {
            start: turn.t0_ms,
            end: turn.t1_ms,
            speaker: turn.speaker_id,
        })
        .collect())
}

/// Gives the lines of "them" the label of the speaker whose turn they overlap most. The speakers past the number
/// a record can name, after "you" and "them", and lines that overlap no turn, stay with "them".
fn relabel(lines: Vec<Line>, turns: &[Turn]) -> (Vec<Line>, Vec<String>) {
    let mut labels: Vec<i32> = Vec::new();
    let relabelled = lines
        .into_iter()
        .map(|mut line| {
            if line.speaker != THEM {
                return line;
            }
            let best = turns
                .iter()
                .map(|turn| (turn, (line.end.min(turn.end) - line.start.max(turn.start)).max(0)))
                .filter(|(_, overlap)| *overlap > 0)
                .max_by_key(|(_, overlap)| *overlap);
            let Some((turn, _)) = best else {
                return line;
            };
            let position = match labels.iter().position(|label| *label == turn.speaker) {
                Some(position) => position,
                None if labels.len() < MAX_SPEAKERS - 2 => {
                    labels.push(turn.speaker);
                    labels.len() - 1
                }
                None => return line,
            };
            line.speaker = format!("S{}", position + 1);
            line
        })
        .collect();
    let names = (1..=labels.len()).map(|number| format!("S{number}")).collect();
    (relabelled, names)
}

/// The sound-playing programs that mean a call, by the names PulseAudio gives them.
const CALL_PROGRAMS: [&str; 7] = ["zoom", "teams", "slack", "webex", "skype", "discord", "signal"];

/// Whether a program that is usually a call is using the microphone now. Reads `pactl`, so it blocks.
pub fn call_in_progress() -> bool {
    let Ok(output) = std::process::Command::new("pactl")
        .args(["list", "source-outputs"])
        .stdin(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .output()
    else {
        return false;
    };
    String::from_utf8_lossy(&output.stdout)
        .lines()
        .map(str::trim)
        .filter(|line| line.starts_with("application.name") || line.starts_with("application.process.binary"))
        .map(str::to_lowercase)
        .any(|line| CALL_PROGRAMS.iter().any(|program| line.contains(program)))
}

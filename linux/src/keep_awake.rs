// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! Keeps the computer awake while a coding agent runs, and says when the run ends or goes quiet. The computer is
//! held awake from the first agent that shows up until the last one is gone. It can also be held until the
//! person turns it off, or until a program they pick ends. It is held through systemd-logind, the way the
//! desktop's own "inhibit" tools do it.

use crate::storage::now_millis;
use std::collections::HashSet;
use std::fs;
use std::os::unix::fs::MetadataExt;
use std::path::Path;
use std::time::{Duration, Instant};
use tokio::sync::mpsc::UnboundedSender;
use zbus::Connection;
use zbus::zvariant::OwnedFd;

struct Agent {
    /// The program's file name, lowercase.
    program: &'static str,
    title: &'static str,
}

const AGENTS: [Agent; 6] = [
    Agent { program: "claude", title: "Claude Code" },
    Agent { program: "codex", title: "Codex" },
    Agent { program: "gemini", title: "Gemini CLI" },
    Agent { program: "grok", title: "Grok" },
    Agent { program: "aider", title: "Aider" },
    Agent { program: "cursor-agent", title: "Cursor Agent" },
];

/// Programs that run other programs, so the program is found in their first argument.
const RUNTIMES: [&str; 6] = ["node", "bun", "deno", "python", "python3", "ruby"];

const POLL_INTERVAL: Duration = Duration::from_secs(5);
/// How long to wait for an agent to start before giving up.
const START_GRACE: Duration = Duration::from_secs(120);
/// Less than this share of one processor over the whole window counts as quiet.
const QUIET_SHARE: f64 = 0.01;
/// Fewer bytes than this written over the whole window count as no output.
const QUIET_OUTPUT_BYTES: u64 = 1;
/// Ten minutes of quiet is a stall.
pub const STALL_WINDOW: Duration = Duration::from_secs(600);
const NANOSECONDS_PER_SECOND: f64 = 1_000_000_000.0;

const LOGIND_BUS: &str = "org.freedesktop.login1";
const LOGIND_PATH: &str = "/org/freedesktop/login1";
const LOGIND_MANAGER: &str = "org.freedesktop.login1.Manager";
const UPOWER_BUS: &str = "org.freedesktop.UPower";
const UPOWER_PATH: &str = "/org/freedesktop/UPower";
const INHIBIT_REASON: &str = "Keeping this computer awake while an agent runs";
const INHIBIT_REASON_ASKED: &str = "Keeping this computer awake because you asked";
/// The longest part of a program's command line that the list shows.
const MAX_COMMAND_LINE_CHARS: usize = 300;
/// The field of `/proc/<pid>/stat` that tells when the program started, counted from the state (field 3) as 0.
const START_TIME_FIELD: usize = 19;
const INHIBIT_WHO: &str = "Yank";
const INHIBIT_MODE: &str = "block";
const INHIBIT_SLEEP: &str = "sleep:idle";
const INHIBIT_LID: &str = "handle-lid-switch";
const THERMAL_ZONES: &str = "/sys/class/thermal";
const THERMAL_ZONE_PREFIX: &str = "thermal_zone";
/// A thermal zone at or above this lets the lid work as usual, so that a closed computer does not cook in a bag.
const LID_HOT_MILLICELSIUS: i64 = 85_000;
/// The lid is held again once every thermal zone is below this.
const LID_COOL_MILLICELSIUS: i64 = 75_000;
/// The field of `/proc/<pid>/io` that counts the bytes a program has written, including to its terminal.
const WRITTEN_BYTES_FIELD: &str = "wchar:";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Session {
    pub agents: Vec<String>,
    pub started_at_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Event {
    Finished { session: Session, ended_at_ms: i64 },
    Stalled { session: Session },
    /// No agent started in time, so nothing was kept awake.
    NoAgent,
    /// The computer could not be held awake.
    CannotHold,
    /// The lid can be closed without the computer sleeping, or can no longer be.
    LidHeld(bool),
    /// The computer is too hot to be closed, so the lid works as usual.
    LidHot,
    /// The lid could not be held open; the computer is still kept awake.
    LidFailed,
    /// The program the computer was held awake for has ended.
    ProgramEnded { session: Session, ended_at_ms: i64 },
    /// The time the computer was held awake for has passed.
    TimeUp,
}

/// What a hold on the computer waits for before it lets go.
pub enum Until {
    TurnedOff,
    ProgramEnds(Program),
    After(Duration),
}

pub struct Options {
    /// Programs to watch besides the known agents, by file name.
    pub extra_programs: Vec<String>,
    /// Keep working with the lid closed, while on power.
    pub lid_closed: bool,
}

struct Watched {
    program: String,
    title: String,
}

/// A program that is running, as the list of programs to wait for shows it.
#[derive(Debug, Clone)]
pub struct Program {
    pub pid: u32,
    /// The program's file name.
    pub name: String,
    /// The words the program was started with.
    pub command_line: String,
    /// When the program started, in clock ticks since boot. With the pid it tells it from a later program that
    /// gets the same pid.
    started_at_ticks: u64,
}

struct ProcessEntry {
    pid: u32,
    /// The program's file name.
    name: String,
    /// The words the program was started with.
    arguments: Vec<String>,
    cpu_nanoseconds: u64,
    /// Bytes the program has written so far, or 0 when this computer does not say.
    written_bytes: u64,
    started_at_ticks: u64,
}

/// Watches until the work ends or the task is stopped. Stopping the task lets go of everything it holds.
pub async fn watch(options: Options, events: UnboundedSender<Event>) {
    let watched = watched_programs(&options.extra_programs);
    let begun = Instant::now();
    let connection = match Connection::system().await {
        Ok(connection) => connection,
        Err(err) => {
            eprintln!("yank: could not reach the system bus to keep the computer awake: {err}");
            let _ = events.send(Event::CannotHold);
            return;
        }
    };
    let mut state = State::new(connection);
    loop {
        let running = match tokio::task::spawn_blocking(running_processes).await {
            Ok(running) => running,
            Err(err) => {
                eprintln!("yank: could not list the running programs: {err}");
                let _ = events.send(Event::NoAgent);
                return;
            }
        };
        if !state.poll(&watched, &running, begun, &options, &events).await {
            return;
        }
        tokio::time::sleep(POLL_INTERVAL).await;
    }
}

/// Keeps the computer awake until the task is stopped, the program ends or the time passes.
pub async fn hold(until: Until, events: UnboundedSender<Event>) {
    let connection = match Connection::system().await {
        Ok(connection) => connection,
        Err(err) => {
            eprintln!("yank: could not reach the system bus to keep the computer awake: {err}");
            let _ = events.send(Event::CannotHold);
            return;
        }
    };
    let _awake = match inhibit(&connection, INHIBIT_SLEEP, INHIBIT_REASON_ASKED).await {
        Ok(awake) => awake,
        Err(err) => {
            eprintln!("yank: could not keep the computer awake: {err}");
            let _ = events.send(Event::CannotHold);
            return;
        }
    };
    match until {
        Until::TurnedOff => std::future::pending::<()>().await,
        Until::ProgramEnds(program) => {
            let session = Session {
                agents: vec![program.name.clone()],
                started_at_ms: now_millis(),
            };
            let mut quiet = QuietWatch::new();
            loop {
                match tokio::task::spawn_blocking(running_processes).await {
                    Ok(running) => {
                        let Some(entry) = running
                            .iter()
                            .find(|entry| entry.pid == program.pid && entry.started_at_ticks == program.started_at_ticks)
                        else {
                            let _ = events.send(Event::ProgramEnded {
                                session,
                                ended_at_ms: now_millis(),
                            });
                            return;
                        };
                        if quiet.went_quiet(&[entry], Instant::now()) {
                            let _ = events.send(Event::Stalled { session: session.clone() });
                        }
                    }
                    Err(err) => eprintln!("yank: could not list the running programs: {err}"),
                }
                tokio::time::sleep(POLL_INTERVAL).await;
            }
        }
        Until::After(span) => {
            tokio::time::sleep(span).await;
            let _ = events.send(Event::TimeUp);
        }
    }
}

/// How many coding agents are running now.
pub fn agent_sessions() -> usize {
    let agents = watched_programs(&[]);
    running_processes()
        .iter()
        .filter(|entry| agents.iter().any(|agent| is_program(entry, &agent.program)))
        .count()
}

/// The programs running as this person that can be waited for, by name.
pub fn running_programs() -> Vec<Program> {
    let mut programs: Vec<Program> = running_processes()
        .into_iter()
        .filter(|entry| !entry.arguments.is_empty())
        .map(|entry| Program {
            pid: entry.pid,
            name: entry.name,
            command_line: entry.arguments.join(" ").chars().take(MAX_COMMAND_LINE_CHARS).collect(),
            started_at_ticks: entry.started_at_ticks,
        })
        .collect();
    programs.sort_by_cached_key(|program| (program.name.to_lowercase(), program.pid));
    programs
}

struct State {
    connection: Connection,
    session: Option<Session>,
    awake: Option<OwnedFd>,
    lid: Option<OwnedFd>,
    hot: bool,
    quiet: QuietWatch,
}

impl State {
    fn new(connection: Connection) -> Self {
        Self {
            connection,
            session: None,
            awake: None,
            lid: None,
            hot: false,
            quiet: QuietWatch::new(),
        }
    }

    /// Returns false when watching is over.
    async fn poll(
        &mut self,
        watched: &[Watched],
        running: &[ProcessEntry],
        begun: Instant,
        options: &Options,
        events: &UnboundedSender<Event>,
    ) -> bool {
        let found: Vec<(&ProcessEntry, &Watched)> = running
            .iter()
            .filter_map(|entry| watched.iter().find(|w| is_program(entry, &w.program)).map(|w| (entry, w)))
            .collect();
        let now = Instant::now();
        if found.is_empty() {
            match self.session.take() {
                Some(session) => {
                    let _ = events.send(Event::Finished {
                        session,
                        ended_at_ms: now_millis(),
                    });
                }
                None if now.duration_since(begun) >= START_GRACE => {
                    let _ = events.send(Event::NoAgent);
                }
                None => return true,
            }
            return false;
        }
        let mut titles: Vec<String> = found.iter().map(|(_, w)| w.title.clone()).collect();
        titles.sort();
        titles.dedup();
        let entries: Vec<&ProcessEntry> = found.iter().map(|(entry, _)| *entry).collect();
        match self.session.as_mut() {
            None => {
                if !self.hold_awake().await {
                    let _ = events.send(Event::CannotHold);
                    return false;
                }
                self.session = Some(Session {
                    agents: titles,
                    started_at_ms: now_millis(),
                });
                self.quiet.went_quiet(&entries, now);
            }
            Some(session) => {
                session.agents = titles;
                let session = session.clone();
                if self.quiet.went_quiet(&entries, now) {
                    let _ = events.send(Event::Stalled { session });
                }
            }
        }
        self.follow_power(options.lid_closed, events).await;
        true
    }

    async fn hold_awake(&mut self) -> bool {
        match inhibit(&self.connection, INHIBIT_SLEEP, INHIBIT_REASON).await {
            Ok(fd) => {
                self.awake = Some(fd);
                true
            }
            Err(err) => {
                eprintln!("yank: could not keep the computer awake: {err}");
                false
            }
        }
    }

    /// Holds the lid open while on power and cool, and lets go on battery or when the computer runs hot.
    async fn follow_power(&mut self, lid_closed: bool, events: &UnboundedSender<Event>) {
        if !lid_closed {
            return;
        }
        let on_battery = on_battery(&self.connection).await;
        self.hot = is_hot(self.hot);
        match (self.lid.is_some(), on_battery || self.hot) {
            (false, false) => match inhibit(&self.connection, INHIBIT_LID, INHIBIT_REASON).await {
                Ok(fd) => {
                    self.lid = Some(fd);
                    let _ = events.send(Event::LidHeld(true));
                }
                Err(err) => {
                    eprintln!("yank: could not keep working with the lid closed: {err}");
                    let _ = events.send(Event::LidFailed);
                }
            },
            (true, true) => {
                self.lid = None;
                let _ = events.send(if on_battery { Event::LidHeld(false) } else { Event::LidHot });
            }
            _ => {}
        }
    }
}

/// Tells when the work has gone quiet: no processor time and no output over a whole window.
struct QuietWatch {
    window_start: Option<Instant>,
    window_cpu: u64,
    window_written: u64,
    window_pids: HashSet<u32>,
    reported: bool,
}

impl QuietWatch {
    fn new() -> Self {
        Self {
            window_start: None,
            window_cpu: 0,
            window_written: 0,
            window_pids: HashSet::new(),
            reported: false,
        }
    }

    /// Whether the work has just been found quiet for a whole window. It says so once for each quiet spell.
    fn went_quiet(&mut self, entries: &[&ProcessEntry], now: Instant) -> bool {
        let pids: HashSet<u32> = entries.iter().map(|entry| entry.pid).collect();
        let Some(start) = self.window_start.filter(|_| pids == self.window_pids) else {
            self.reset(entries, now);
            return false;
        };
        let elapsed = now.duration_since(start);
        if elapsed < STALL_WINDOW {
            return false;
        }
        let used = total_cpu(entries).wrapping_sub(self.window_cpu);
        let written = total_written(entries).wrapping_sub(self.window_written);
        let share = used as f64 / (elapsed.as_secs_f64() * NANOSECONDS_PER_SECOND);
        let quiet = share < QUIET_SHARE && written < QUIET_OUTPUT_BYTES;
        let newly_quiet = quiet && !self.reported;
        self.reported = quiet;
        self.reset(entries, now);
        newly_quiet
    }

    fn reset(&mut self, entries: &[&ProcessEntry], now: Instant) {
        self.window_start = Some(now);
        self.window_pids = entries.iter().map(|entry| entry.pid).collect();
        self.window_cpu = total_cpu(entries);
        self.window_written = total_written(entries);
    }
}

fn total_cpu(entries: &[&ProcessEntry]) -> u64 {
    entries.iter().fold(0u64, |sum, entry| sum.wrapping_add(entry.cpu_nanoseconds))
}

fn total_written(entries: &[&ProcessEntry]) -> u64 {
    entries.iter().fold(0u64, |sum, entry| sum.wrapping_add(entry.written_bytes))
}

/// Whether the computer is too hot to be held shut. Once hot, it stays so until it has cooled well below the
/// limit. A computer that does not report its heat is taken to be cool.
fn is_hot(was_hot: bool) -> bool {
    let Some(hottest) = hottest_millicelsius() else {
        return false;
    };
    if was_hot { hottest > LID_COOL_MILLICELSIUS } else { hottest >= LID_HOT_MILLICELSIUS }
}

/// The highest temperature any thermal zone reports, in thousandths of a degree Celsius.
fn hottest_millicelsius() -> Option<i64> {
    fs::read_dir(THERMAL_ZONES)
        .ok()?
        .filter_map(Result::ok)
        .filter(|zone| zone.file_name().to_string_lossy().starts_with(THERMAL_ZONE_PREFIX))
        .filter_map(|zone| fs::read_to_string(zone.path().join("temp")).ok()?.trim().parse::<i64>().ok())
        .max()
}

fn watched_programs(extra: &[String]) -> Vec<Watched> {
    AGENTS
        .iter()
        .map(|agent| Watched {
            program: agent.program.to_string(),
            title: agent.title.to_string(),
        })
        .chain(extra.iter().map(|program| Watched {
            program: program.to_lowercase(),
            title: program.clone(),
        }))
        .collect()
}

/// Takes a lock from logind. The lock lasts as long as the returned descriptor is held.
async fn inhibit(connection: &Connection, what: &str, reason: &str) -> Result<OwnedFd, zbus::Error> {
    let reply = connection
        .call_method(
            Some(LOGIND_BUS),
            LOGIND_PATH,
            Some(LOGIND_MANAGER),
            "Inhibit",
            &(what, INHIBIT_WHO, reason, INHIBIT_MODE),
        )
        .await?;
    Ok(reply.body().deserialize::<OwnedFd>()?)
}

/// Whether the computer runs on its battery. A computer that cannot say is taken to be on power.
async fn on_battery(connection: &Connection) -> bool {
    let answer = async {
        let proxy = zbus::Proxy::new(connection, UPOWER_BUS, UPOWER_PATH, UPOWER_BUS).await?;
        proxy.get_property::<bool>("OnBattery").await
    }
    .await;
    answer.unwrap_or_else(|err| {
        eprintln!("yank: could not ask whether the computer is on battery: {err}");
        false
    })
}

/// Whether the program is the named one, whether it runs on its own or inside `node` and similar.
fn is_program(entry: &ProcessEntry, name: &str) -> bool {
    if matches_name(&entry.name, name) {
        return true;
    }
    if entry.arguments.first().is_some_and(|first| matches_name(file_name(first), name)) {
        return true;
    }
    RUNTIMES.contains(&entry.name.as_str())
        && entry.arguments.get(1).is_some_and(|script| {
            Path::new(script)
                .components()
                .any(|part| matches_name(&part.as_os_str().to_string_lossy(), name))
        })
}

fn matches_name(file: &str, name: &str) -> bool {
    let stem = Path::new(file)
        .file_stem()
        .map(|stem| stem.to_string_lossy().to_lowercase())
        .unwrap_or_default();
    stem == name || stem.starts_with(&format!("{name}-"))
}

fn file_name(path: &str) -> &str {
    Path::new(path).file_name().and_then(|name| name.to_str()).unwrap_or(path)
}

/// The programs running as this person, with the processor time each has used.
fn running_processes() -> Vec<ProcessEntry> {
    let Ok(listing) = fs::read_dir("/proc") else {
        eprintln!("yank: could not read /proc");
        return Vec::new();
    };
    // SAFETY: geteuid has no preconditions and cannot fail.
    let own_uid = unsafe { libc::geteuid() };
    // SAFETY: sysconf with a valid name has no other preconditions.
    let ticks_per_second = unsafe { libc::sysconf(libc::_SC_CLK_TCK) };
    let nanoseconds_per_tick = if ticks_per_second > 0 {
        NANOSECONDS_PER_SECOND as u64 / ticks_per_second as u64
    } else {
        return Vec::new();
    };
    let own_pid = std::process::id();
    listing
        .filter_map(Result::ok)
        .filter_map(|entry| {
            let pid: u32 = entry.file_name().to_str()?.parse().ok()?;
            if pid == own_pid || entry.metadata().ok()?.uid() != own_uid {
                return None;
            }
            let dir = entry.path();
            let stat = stat_after_name(&dir)?;
            let ticks = cpu_ticks(&stat)?;
            let started_at_ticks = start_ticks(&stat)?;
            let arguments: Vec<String> = fs::read(dir.join("cmdline"))
                .ok()?
                .split(|byte| *byte == 0)
                .filter(|part| !part.is_empty())
                .map(|part| String::from_utf8_lossy(part).into_owned())
                .collect();
            let name = fs::read_link(dir.join("exe"))
                .ok()
                .and_then(|path| path.file_name().map(|name| name.to_string_lossy().into_owned()))
                .or_else(|| {
                    fs::read_to_string(dir.join("comm"))
                        .ok()
                        .map(|comm| comm.trim().to_string())
                })?;
            Some(ProcessEntry {
                pid,
                name,
                arguments,
                cpu_nanoseconds: ticks.saturating_mul(nanoseconds_per_tick),
                written_bytes: written_bytes(&dir),
                started_at_ticks,
            })
        })
        .collect()
}

/// The bytes the program has written so far, from `/proc/<pid>/io`. A program that does not let it be read counts
/// as having written nothing, which leaves the processor time to tell whether it is working.
fn written_bytes(dir: &Path) -> u64 {
    fs::read_to_string(dir.join("io"))
        .ok()
        .and_then(|io| {
            io.lines()
                .find_map(|line| line.strip_prefix(WRITTEN_BYTES_FIELD))
                .and_then(|value| value.trim().parse().ok())
        })
        .unwrap_or(0)
}

/// What `/proc/<pid>/stat` holds after the program's name, which sits in parentheses and may hold spaces. It starts
/// with the state, field 3 of the line.
fn stat_after_name(dir: &Path) -> Option<String> {
    let stat = fs::read_to_string(dir.join("stat")).ok()?;
    Some(stat[stat.rfind(')')? + 1..].to_string())
}

/// User and system time the process has used, in clock ticks.
fn cpu_ticks(stat: &str) -> Option<u64> {
    let fields: Vec<&str> = stat.split_whitespace().collect();
    // Fields 14 and 15 of the line, counted from 1; the state is field 3 and comes first here.
    let user: u64 = fields.get(11)?.parse().ok()?;
    let system: u64 = fields.get(12)?.parse().ok()?;
    Some(user + system)
}

/// When the process started, in clock ticks since boot.
fn start_ticks(stat: &str) -> Option<u64> {
    stat.split_whitespace().nth(START_TIME_FIELD)?.parse().ok()
}

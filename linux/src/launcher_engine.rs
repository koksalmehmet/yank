// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use crate::commands::{COMMAND_CATALOGUE, CommandId};
use crate::config::{AppSortOrder, Settings};
use crate::digest::Digest;
use crate::meeting::{DAY_AND_MONTH, MILLIS_PER_SECOND, WEEKDAY, format_local};
use crate::storage::{ClipItem, ClipKind, ItemUsage, SnippetItem, format_compact_age};
use crate::sync::saved::{KIND_FILE, KIND_MEETING, KIND_NOTE, KIND_PAGE, KIND_VOICE, SavedRecord};
use gtk4::gio;
use gtk4::prelude::*;
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};

const MAX_RESULTS_PER_GROUP: usize = 6;
const MAX_RECENT: usize = 8;
const MAX_SAVED: usize = 6;
const MAX_FILE_SCAN_PER_DIR: usize = 200;
const KEYWORD_PREFIX: char = ';';
const QUERY_BLANK: &str = "{query}";
const KEYWORD_MATCH_SCORE: i32 = 1500;
const CALCULATOR_SCORE: i32 = 1200;
const MILLIS_PER_MINUTE: i64 = 60 * MILLIS_PER_SECOND;
const CLOCK_TIME: &str = "%H:%M";
const RELATED_LABEL: &str = "related";
const SECONDS_PER_MINUTE: i64 = 60;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ResultGroup {
    Morning,
    Recent,
    Saved,
    Clips,
    Applications,
    Files,
    KeepAwake,
    Commands,
    Calculator,
    WebSearch,
}

impl ResultGroup {
    pub fn title(self) -> &'static str {
        match self {
            Self::Morning => "This morning",
            Self::Recent => "Recent",
            Self::Saved => "Saved",
            Self::Clips => "Clips",
            Self::Applications => "Apps",
            Self::Files => "Files",
            Self::KeepAwake => "Keep awake",
            Self::Commands => "Commands",
            Self::Calculator | Self::WebSearch => "",
        }
    }
}

#[derive(Debug, Clone)]
pub enum LauncherAction {
    LaunchApp { desktop_id: String },
    OpenFile { path: PathBuf },
    PasteClip { clip_id: String, text: Option<String> },
    CopySnippet { content: String },
    CopyText { text: String, feedback: String },
    RunCommand { command: CommandId },
    OpenAddress { url: String },
    /// A note, a page or a file of Saved.
    OpenSaved { id: String },
}

#[derive(Debug, Clone)]
pub enum RowIcon {
    Gio(gio::Icon),
    Named(String),
    ColorSwatch(String),
}

#[derive(Debug, Clone)]
pub struct LauncherItem {
    pub item_key: String,
    pub group: ResultGroup,
    pub title: String,
    pub secondary: String,
    pub title_mono: bool,
    pub secondary_mono: bool,
    pub icon: RowIcon,
    pub action: LauncherAction,
    pub score: i32,
    pub primary_verb: &'static str,
    pub saved: bool,
}

#[derive(Debug, Clone)]
pub struct DesktopAppEntry {
    pub desktop_id: String,
    pub name: String,
    pub description: String,
    pub executable: String,
    pub icon: Option<gio::Icon>,
}

pub fn load_desktop_apps() -> Vec<DesktopAppEntry> {
    let mut apps = Vec::new();
    for info in gio::AppInfo::all() {
        if !info.should_show() {
            continue;
        }
        let Some(desktop_id) = info.id().map(|s| s.to_string()) else {
            continue;
        };
        let name = info.display_name().to_string();
        if name.is_empty() {
            continue;
        }
        let description = info.description().map(|s| s.to_string()).unwrap_or_default();
        let executable = info
            .executable()
            .map(|p| p.to_string_lossy().to_string())
            .unwrap_or_default();
        apps.push(DesktopAppEntry {
            desktop_id,
            name,
            description,
            executable,
            icon: info.icon(),
        });
    }
    apps
}

/// What the panel asks the computer about while it builds the rows.
pub struct PanelLive<'a> {
    /// The daily digest, when the panel is to show it above the recent clips.
    pub morning: Option<&'a Digest>,
    /// Whether Keep awake for agents is on and how many agents run. Asked only when its row is among the results.
    pub agent_watch: &'a dyn Fn() -> AgentWatch,
}

/// What the Keep awake row for agents says about the agents on this computer.
pub struct AgentWatch {
    pub on: bool,
    pub sessions: usize,
}

pub fn query_panel(
    raw_query: &str,
    settings: &Settings,
    apps: &[DesktopAppEntry],
    clips: &[ClipItem],
    snippets: &[SnippetItem],
    saved: &[SavedRecord],
    usage_rows: &[ItemUsage],
    local_device: &str,
    live: &PanelLive,
) -> Vec<LauncherItem> {
    let query = raw_query.trim();
    if query.is_empty() {
        return build_default_results(clips, snippets, saved, local_device, live.morning);
    }
    let usage_map: HashMap<&str, &ItemUsage> = usage_rows
        .iter()
        .map(|u| (u.item_key.as_str(), u))
        .collect();
    build_search_results(query, settings, apps, clips, snippets, saved, &usage_map, local_device, live)
}

fn build_default_results(
    clips: &[ClipItem],
    snippets: &[SnippetItem],
    saved_records: &[SavedRecord],
    local_device: &str,
    morning: Option<&Digest>,
) -> Vec<LauncherItem> {
    let mut top_rows = morning.map(|digest| morning_rows(digest, saved_records)).unwrap_or_default();
    let brought_back: Vec<&str> = morning
        .map(|digest| digest.resurfaced.iter().map(|item| item.id.as_str()).collect())
        .unwrap_or_default();
    // File clips are clips, so they sit among the recent ones by the time they were made.
    let mut recent: Vec<(i64, LauncherItem)> = clips
        .iter()
        .filter(|clip| !clip.pinned)
        .map(|clip| (clip.timestamp_ms, clip_to_item(clip, ResultGroup::Recent, 0, local_device)))
        .chain(
            saved_records
                .iter()
                .filter(|record| record.is_file_clip())
                .map(|record| (record.created_at_ms, saved_to_item(record, ResultGroup::Recent, 0))),
        )
        .collect();
    recent.sort_by_key(|(at, _)| std::cmp::Reverse(*at));
    let mut out: Vec<LauncherItem> = Vec::new();
    out.append(&mut top_rows);
    out.extend(recent.into_iter().take(MAX_RECENT).map(|(_, item)| item));

    let mut library: Vec<&SavedRecord> = saved_records
        .iter()
        .filter(|record| is_saved_record(record) && !brought_back.contains(&record.id.as_str()))
        .collect();
    library.sort_by_key(|record| std::cmp::Reverse(record.newest_change_ms()));
    let mut saved: Vec<LauncherItem> = library
        .into_iter()
        .map(|record| saved_to_item(record, ResultGroup::Saved, 0))
        .collect();
    saved.extend(snippets.iter().map(|snippet| snippet_to_item(snippet, ResultGroup::Saved, 0)));
    saved.extend(
        clips
            .iter()
            .filter(|clip| clip.pinned)
            .map(|clip| clip_to_item(clip, ResultGroup::Saved, 0, local_device)),
    );
    saved.truncate(MAX_SAVED);
    out.extend(saved);
    out
}

/// The rows of the daily digest: the agent runs that ended, the meetings with to-dos for the person, then what is
/// brought back from Saved.
fn morning_rows(digest: &Digest, saved: &[SavedRecord]) -> Vec<LauncherItem> {
    let runs = digest.runs.iter().map(|run| LauncherItem {
        item_key: format!("digest:run:{}", run.at_ms),
        group: ResultGroup::Morning,
        title: run.title.clone(),
        secondary: clock_time(run.at_ms),
        title_mono: false,
        secondary_mono: false,
        icon: RowIcon::Named(if run.finished { "emblem-ok-symbolic" } else { "dialog-warning-symbolic" }.to_string()),
        action: LauncherAction::CopyText {
            text: [run.title.as_str(), run.body.as_str()]
                .iter()
                .filter(|part| !part.is_empty())
                .copied()
                .collect::<Vec<_>>()
                .join("\n"),
            feedback: "Copied".to_string(),
        },
        score: 0,
        primary_verb: "Open",
        saved: false,
    });
    let meetings = digest.meetings.iter().map(|meeting| {
        let noun = if meeting.open == 1 { "open to-do" } else { "open to-dos" };
        LauncherItem {
            item_key: format!("digest:meeting:{}", meeting.meeting_id),
            group: ResultGroup::Morning,
            title: format!(
                "{} {noun} for you from {}",
                meeting.open,
                meeting.meeting.as_deref().unwrap_or("a meeting")
            ),
            secondary: weekday(meeting.at_ms),
            title_mono: false,
            secondary_mono: false,
            icon: RowIcon::Named("system-users-symbolic".to_string()),
            action: LauncherAction::OpenSaved { id: meeting.meeting_id.clone() },
            score: 0,
            primary_verb: "Open",
            saved: false,
        }
    });
    let brought_back = digest
        .resurfaced
        .iter()
        .filter_map(|item| saved.iter().find(|record| record.id == item.id).map(|record| (record, item.related)))
        .map(|(record, related)| {
            let mut row = saved_to_item(record, ResultGroup::Morning, 0);
            if related {
                row.secondary = if row.secondary.is_empty() {
                    RELATED_LABEL.to_string()
                } else {
                    format!("{RELATED_LABEL} · {}", row.secondary)
                };
            }
            row
        });
    runs.chain(meetings).chain(brought_back).collect()
}

/// A moment as "03:12".
fn clock_time(at_ms: i64) -> String {
    format_local(at_ms, CLOCK_TIME)
}

/// A moment's day of the week, as "Thu".
fn weekday(at_ms: i64) -> String {
    format_local(at_ms, WEEKDAY)
}

/// Whether Saved shows the record: a note, a page, or a file the person saved.
fn is_saved_record(record: &SavedRecord) -> bool {
    match record.kind.as_str() {
        KIND_NOTE | KIND_PAGE | KIND_MEETING | KIND_VOICE => true,
        KIND_FILE => record.is_kept(),
        _ => false,
    }
}

fn build_search_results(
    query: &str,
    settings: &Settings,
    apps: &[DesktopAppEntry],
    clips: &[ClipItem],
    snippets: &[SnippetItem],
    saved_records: &[SavedRecord],
    usage: &HashMap<&str, &ItemUsage>,
    local_device: &str,
    live: &PanelLive,
) -> Vec<LauncherItem> {
    let q_lower = query.to_ascii_lowercase();
    let mut candidates: Vec<LauncherItem> = Vec::new();

    if let Some(answer) = evaluate_expression(query) {
        candidates.push(LauncherItem {
            item_key: format!("calc:{query}"),
            group: ResultGroup::Calculator,
            title: answer.clone(),
            secondary: format!("= {query}"),
            title_mono: false,
            secondary_mono: false,
            icon: RowIcon::Named("accessories-calculator-symbolic".to_string()),
            action: LauncherAction::CopyText {
                text: answer.clone(),
                feedback: format!("Copied {answer}"),
            },
            score: CALCULATOR_SCORE,
            primary_verb: "Copy",
            saved: false,
        });
    }

    if settings.search_apps {
        let mut matched_apps: Vec<LauncherItem> = Vec::new();
        for app in sorted_apps(apps, settings.app_sort, usage) {
            let key = format!("app:{}", app.desktop_id);
            let mut score = match_score(&q_lower, &app.name, &[&app.description, &app.executable]);
            if score > 0
                && let Some(u) = usage.get(key.as_str())
            {
                score += (u.use_count.min(20) * 4) as i32;
            }
            if score > 0 {
                matched_apps.push(app_to_item(app, ResultGroup::Applications, score));
            }
        }
        matched_apps.sort_by(|a, b| b.score.cmp(&a.score).then_with(|| a.title.cmp(&b.title)));
        candidates.extend(matched_apps.into_iter().take(MAX_RESULTS_PER_GROUP));
    }

    if settings.search_clips {
        let mut matched_clips: Vec<LauncherItem> = Vec::new();
        for clip in clips {
            let title = clip.display_title();
            let full = clip.text_content.as_deref().unwrap_or("");
            let source = clip.source_app.as_deref().unwrap_or("");
            let score = match_score(&q_lower, &title, &[full, source]);
            if score > 0 {
                let group = if clip.pinned {
                    ResultGroup::Saved
                } else {
                    ResultGroup::Clips
                };
                matched_clips.push(clip_to_item(clip, group, score, local_device));
            }
        }
        matched_clips.sort_by_key(|a| std::cmp::Reverse(a.score));
        candidates.extend(matched_clips.into_iter().take(MAX_RESULTS_PER_GROUP));
    }

    if settings.search_files {
        let mut matched_files = search_user_files(&q_lower, usage);
        matched_files.sort_by(|a, b| b.score.cmp(&a.score).then_with(|| a.title.cmp(&b.title)));
        candidates.extend(matched_files.into_iter().take(MAX_RESULTS_PER_GROUP));
    }

    if settings.search_snippets {
        let mut matched = matched_saved_items(query, snippets);
        matched.extend(matched_library_items(&q_lower, saved_records));
        matched.sort_by_key(|item| std::cmp::Reverse(item.score));
        candidates.extend(matched.into_iter().take(MAX_RESULTS_PER_GROUP));
    }

    if settings.search_clips {
        candidates.extend(
            saved_records
                .iter()
                .filter(|record| record.is_file_clip())
                .filter_map(|record| {
                    let score = match_score(&q_lower, &record.name(), &[]);
                    (score > 0).then(|| saved_to_item(record, ResultGroup::Clips, score))
                })
                .take(MAX_RESULTS_PER_GROUP),
        );
    }

    let mut matched_cmds: Vec<LauncherItem> = Vec::new();
    for spec in COMMAND_CATALOGUE.iter().filter(|spec| spec.id.is_available(settings)) {
        let row_title = spec.id.keep_awake_row_title();
        let score = match_score(&q_lower, spec.title, spec.keywords)
            .max(row_title.map_or(0, |title| match_score(&q_lower, title, &[])));
        if score > 0 {
            matched_cmds.push(command_to_item(spec, settings, score, live));
        }
    }
    matched_cmds.sort_by_key(|a| std::cmp::Reverse(a.score));
    candidates.extend(matched_cmds.into_iter().take(MAX_RESULTS_PER_GROUP));

    let mut out = group_by_best_match(candidates);

    let encoded_query = url_encode(query);
    let url = settings
        .web_search_url
        .replace("{query}", &encoded_query)
        .replace("%s", &encoded_query);
    out.push(LauncherItem {
        item_key: format!("web:{query}"),
        group: ResultGroup::WebSearch,
        title: format!("Search the web for \"{query}\""),
        secondary: String::new(),
        title_mono: false,
        secondary_mono: false,
        icon: RowIcon::Named("web-browser-symbolic".to_string()),
        action: LauncherAction::OpenAddress { url },
        score: 0,
        primary_verb: "Search",
        saved: false,
    });
    out
}

/// Saved items matching the query. A keyword followed by text fills the item's `{query}` blank.
fn matched_saved_items(query: &str, snippets: &[SnippetItem]) -> Vec<LauncherItem> {
    let bare = query.strip_prefix(KEYWORD_PREFIX).unwrap_or(query);
    let q_lower = bare.to_ascii_lowercase();
    let (first_word, argument) = match bare.split_once(char::is_whitespace) {
        Some((word, rest)) => (word, rest.trim()),
        None => (bare, ""),
    };
    let mut items: Vec<LauncherItem> = Vec::new();
    for snippet in snippets {
        let keyword = snippet.keyword.as_deref().unwrap_or("");
        if !argument.is_empty()
            && !keyword.is_empty()
            && keyword.eq_ignore_ascii_case(first_word)
            && snippet.content.contains(QUERY_BLANK)
        {
            let mut filled = snippet.clone();
            filled.title = snippet.title.replace(QUERY_BLANK, argument);
            filled.content = if snippet.opens_address() {
                snippet.content.replace(QUERY_BLANK, &url_encode(argument))
            } else {
                snippet.content.replace(QUERY_BLANK, argument)
            };
            items.push(snippet_to_item(&filled, ResultGroup::Saved, KEYWORD_MATCH_SCORE));
            continue;
        }
        let group = snippet.group.as_deref().unwrap_or("");
        let score = match_score(&q_lower, &snippet.title, &[keyword, group, &snippet.content]);
        if score > 0 {
            items.push(snippet_to_item(snippet, ResultGroup::Saved, score));
        }
    }
    items.sort_by_key(|a| std::cmp::Reverse(a.score));
    items
}

/// Notes, pages and files of Saved that match the query by name, group, address or, for a note, its text.
fn matched_library_items(q_lower: &str, saved_records: &[SavedRecord]) -> Vec<LauncherItem> {
    saved_records
        .iter()
        .filter(|record| is_saved_record(record))
        .filter_map(|record| {
            let name = record.name();
            let group = record.group().unwrap_or_default();
            let address = record.address().unwrap_or_default();
            let text = record.text();
            let transcript = record.transcript().unwrap_or_default();
            let score = match_score(q_lower, &name, &[&group, &address, &text, &transcript]);
            (score > 0).then(|| saved_to_item(record, ResultGroup::Saved, score))
        })
        .collect()
}

/// Orders groups by their best match, and rows inside a group by score.
fn group_by_best_match(candidates: Vec<LauncherItem>) -> Vec<LauncherItem> {
    let mut groups: Vec<(ResultGroup, Vec<LauncherItem>)> = Vec::new();
    for item in candidates {
        match groups.iter_mut().find(|(group, _)| *group == item.group) {
            Some((_, items)) => items.push(item),
            None => groups.push((item.group, vec![item])),
        }
    }
    for (_, items) in groups.iter_mut() {
        items.sort_by_key(|a| std::cmp::Reverse(a.score));
    }
    groups.sort_by_key(|(_, items)| {
        std::cmp::Reverse(items.first().map(|item| item.score).unwrap_or(0))
    });
    groups.into_iter().flat_map(|(_, items)| items).collect()
}

fn sorted_apps<'a>(
    apps: &'a [DesktopAppEntry],
    order: AppSortOrder,
    usage: &HashMap<&str, &ItemUsage>,
) -> Vec<&'a DesktopAppEntry> {
    let mut list: Vec<&DesktopAppEntry> = apps.iter().collect();
    list.sort_by(|a, b| {
        let ua = usage.get(format!("app:{}", a.desktop_id).as_str()).copied();
        let ub = usage.get(format!("app:{}", b.desktop_id).as_str()).copied();
        match order {
            AppSortOrder::MostUsed => {
                let ca = ua.map(|u| u.use_count).unwrap_or(0);
                let cb = ub.map(|u| u.use_count).unwrap_or(0);
                cb.cmp(&ca).then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
            }
            AppSortOrder::RecentlyUsed => {
                let ta = ua.map(|u| u.last_used_ms).unwrap_or(0);
                let tb = ub.map(|u| u.last_used_ms).unwrap_or(0);
                tb.cmp(&ta).then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
            }
            AppSortOrder::Name => a.name.to_lowercase().cmp(&b.name.to_lowercase()),
        }
    });
    list
}

fn search_user_files(q_lower: &str, usage: &HashMap<&str, &ItemUsage>) -> Vec<LauncherItem> {
    let Some(home) = std::env::var_os("HOME").map(PathBuf::from) else {
        return Vec::new();
    };
    let roots = [
        home.join("Documents"),
        home.join("Downloads"),
        home.join("Desktop"),
        home.clone(),
    ];
    let mut results = Vec::new();
    let mut seen = std::collections::HashSet::new();

    for root in roots {
        let Ok(entries) = fs::read_dir(&root) else {
            continue;
        };
        for entry in entries.flatten().take(MAX_FILE_SCAN_PER_DIR) {
            let path = entry.path();
            if !seen.insert(path.clone()) {
                continue;
            }
            let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            if name.starts_with('.') {
                continue;
            }
            let mut score = match_score(q_lower, name, &[]);
            if score == 0 {
                continue;
            }
            let key = format!("file:{}", path.display());
            if let Some(u) = usage.get(key.as_str()) {
                score += (u.use_count.min(20) * 4) as i32;
            }
            let parent_label = path
                .parent()
                .and_then(Path::file_name)
                .and_then(|s| s.to_str())
                .unwrap_or("Home")
                .to_string();
            let icon = file_icon_for_path(&path);
            results.push(LauncherItem {
                item_key: key,
                group: ResultGroup::Files,
                title: name.to_string(),
                secondary: parent_label,
                title_mono: false,
                secondary_mono: false,
                icon,
                action: LauncherAction::OpenFile { path },
                score,
                primary_verb: "Open",
                saved: false,
            });
        }
    }
    results
}

fn file_icon_for_path(path: &Path) -> RowIcon {
    if path.is_dir() {
        return RowIcon::Named("folder".to_string());
    }
    let (content_type, _) = gio::content_type_guess(Some(path), None);
    let icon = gio::content_type_get_icon(&content_type);
    RowIcon::Gio(icon)
}

fn app_to_item(app: &DesktopAppEntry, group: ResultGroup, score: i32) -> LauncherItem {
    let icon = match &app.icon {
        Some(gicon) => RowIcon::Gio(gicon.clone()),
        None => RowIcon::Named("application-x-executable".to_string()),
    };
    LauncherItem {
        item_key: format!("app:{}", app.desktop_id),
        group,
        title: app.name.clone(),
        secondary: String::new(),
        title_mono: false,
        secondary_mono: false,
        icon,
        action: LauncherAction::LaunchApp {
            desktop_id: app.desktop_id.clone(),
        },
        score,
        primary_verb: "Open",
        saved: false,
    }
}

fn clip_to_item(
    clip: &ClipItem,
    group: ResultGroup,
    score: i32,
    local_device: &str,
) -> LauncherItem {
    let icon = if let Some(swatch) = clip.swatch_color() {
        RowIcon::ColorSwatch(swatch)
    } else {
        let name = match clip.kind {
            ClipKind::Link => "emblem-symbolic-link",
            ClipKind::Code => "utilities-terminal-symbolic",
            ClipKind::Image => "image-x-generic-symbolic",
            _ => "text-x-generic-symbolic",
        };
        RowIcon::Named(name.to_string())
    };
    let age = format_compact_age(clip.timestamp_ms);
    let from_other_device = !clip.device_origin.is_empty() && clip.device_origin != local_device;
    let secondary = if from_other_device {
        format!("{} · {age}", clip.device_origin)
    } else {
        age
    };
    LauncherItem {
        item_key: format!("clip:{}", clip.id),
        group,
        title: clip.display_title(),
        secondary,
        title_mono: clip.kind == ClipKind::Code,
        secondary_mono: false,
        icon,
        action: LauncherAction::PasteClip {
            clip_id: clip.id.clone(),
            text: clip.text_content.clone(),
        },
        score,
        primary_verb: "Paste",
        saved: clip.pinned,
    }
}

fn snippet_to_item(snippet: &SnippetItem, group: ResultGroup, score: i32) -> LauncherItem {
    let opens = snippet.opens_address();
    LauncherItem {
        item_key: format!("snippet:{}", snippet.id),
        group,
        title: snippet.title.clone(),
        secondary: match &snippet.keyword {
            Some(kw) if !kw.is_empty() => format!("{KEYWORD_PREFIX}{kw}"),
            _ => String::new(),
        },
        title_mono: false,
        secondary_mono: true,
        icon: RowIcon::Named(if opens { "web-browser-symbolic" } else { "text-x-generic-symbolic" }.to_string()),
        action: if opens {
            LauncherAction::OpenAddress {
                url: snippet.content.replace(QUERY_BLANK, ""),
            }
        } else {
            LauncherAction::CopySnippet {
                content: snippet.content.clone(),
            }
        },
        score,
        primary_verb: if opens { "Open" } else { "Paste" },
        saved: true,
    }
}

fn saved_to_item(record: &SavedRecord, group: ResultGroup, score: i32) -> LauncherItem {
    let (icon, primary_verb) = match record.kind.as_str() {
        KIND_NOTE => (RowIcon::Named("document-edit-symbolic".to_string()), "Edit"),
        KIND_PAGE => (
            RowIcon::Named("web-browser-symbolic".to_string()),
            if record.has_text() { "Read" } else { "Open" },
        ),
        KIND_MEETING => (RowIcon::Named("audio-input-microphone-symbolic".to_string()), "Open"),
        KIND_VOICE => (RowIcon::Named("audio-x-generic-symbolic".to_string()), "Play"),
        _ => (
            RowIcon::Gio(gio::content_type_get_symbolic_icon(
                &record.mime_type().unwrap_or_default(),
            )),
            "Open",
        ),
    };
    let detail = saved_row_words(record);
    let secondary = match record.group() {
        Some(space) if !detail.is_empty() => format!("{detail} · {space}"),
        Some(space) => space,
        None => detail,
    };
    LauncherItem {
        item_key: format!("saved:{}", record.id),
        group,
        title: record.name(),
        secondary,
        title_mono: false,
        secondary_mono: false,
        icon,
        action: LauncherAction::OpenSaved { id: record.id.clone() },
        score,
        primary_verb,
        saved: record.kind != KIND_FILE || record.is_kept(),
    }
}

/// The words under a Saved row's name, the same as on the Mac: "note", "saved 7 Nov", "meeting · 38 min", a size.
fn saved_row_words(record: &SavedRecord) -> String {
    match record.kind.as_str() {
        KIND_NOTE => "note".to_string(),
        KIND_PAGE => format!("saved {}", day_and_month(record.created_at_ms)),
        KIND_MEETING => match (record.started_at_ms(), record.ended_at_ms()) {
            (Some(started), Some(ended)) => {
                let minutes = ((ended - started) / MILLIS_PER_MINUTE).max(1);
                format!("meeting · {minutes} min")
            }
            (Some(started), None) => format!("meeting · {}", day_and_month(started)),
            (None, _) => "meeting".to_string(),
        },
        KIND_VOICE => record
            .duration_ms()
            .map_or_else(|| "voice memo".to_string(), |duration| format!("voice memo · {}", format_duration(duration))),
        _ => record.size().map(format_size).unwrap_or_default(),
    }
}

/// A length of time as "1:05".
fn format_duration(duration_ms: i64) -> String {
    let seconds = (duration_ms / MILLIS_PER_SECOND).max(0);
    format!("{}:{:02}", seconds / SECONDS_PER_MINUTE, seconds % SECONDS_PER_MINUTE)
}

/// A day as "7 Nov".
fn day_and_month(at_ms: i64) -> String {
    format_local(at_ms, DAY_AND_MONTH)
}

/// A size as a person reads it: "812 KB", "2.4 MB".
fn format_size(bytes: u64) -> String {
    const KILOBYTE: f64 = 1000.0;
    let value = bytes as f64;
    if value < KILOBYTE {
        format!("{bytes} B")
    } else if value < KILOBYTE * KILOBYTE {
        format!("{:.0} KB", value / KILOBYTE)
    } else if value < KILOBYTE * KILOBYTE * KILOBYTE {
        format!("{:.1} MB", value / (KILOBYTE * KILOBYTE))
    } else {
        format!("{:.1} GB", value / (KILOBYTE * KILOBYTE * KILOBYTE))
    }
}

fn command_to_item(spec: &crate::commands::CommandSpec, settings: &Settings, score: i32, live: &PanelLive) -> LauncherItem {
    let row_title = spec.id.keep_awake_row_title();
    let (secondary, primary_verb) = match spec.id {
        CommandId::TogglePauseCapture if settings.capture_paused => ("Paused".to_string(), "Resume"),
        CommandId::KeepAwakeForAgents => {
            let watch = (live.agent_watch)();
            let sessions = match watch.sessions {
                0 => String::new(),
                1 => "1 session".to_string(),
                many => format!("{many} sessions"),
            };
            (sessions, if watch.on { "Stop" } else { "Start" })
        }
        _ => (String::new(), "Run"),
    };
    LauncherItem {
        item_key: format!("cmd:{:?}", spec.id),
        group: if row_title.is_some() { ResultGroup::KeepAwake } else { ResultGroup::Commands },
        title: row_title.unwrap_or(spec.title).to_string(),
        secondary,
        title_mono: false,
        secondary_mono: false,
        icon: RowIcon::Named(spec.icon_name.to_string()),
        action: LauncherAction::RunCommand { command: spec.id },
        score,
        primary_verb,
        saved: false,
    }
}

pub fn match_score(q_lower: &str, name: &str, extras: &[&str]) -> i32 {
    if q_lower.is_empty() {
        return 0;
    }
    let name_lower = name.to_ascii_lowercase();
    if name_lower == q_lower {
        return 1000;
    }
    if name_lower.starts_with(q_lower) {
        return 850 - (name_lower.len() as i32 - q_lower.len() as i32).min(150);
    }
    if name_lower
        .split(|c: char| !c.is_alphanumeric())
        .any(|word| word.starts_with(q_lower))
    {
        return 680;
    }
    if let Some(pos) = name_lower.find(q_lower) {
        return 540 - (pos as i32).min(120);
    }
    for extra in extras {
        let extra_lower = extra.to_ascii_lowercase();
        if extra_lower == q_lower {
            return 480;
        }
        if extra_lower.starts_with(q_lower) {
            return 420;
        }
        if extra_lower.contains(q_lower) {
            return 320;
        }
    }
    0
}

fn url_encode(input: &str) -> String {
    let mut out = String::with_capacity(input.len() * 2);
    for b in input.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(b as char);
            }
            b' ' => out.push('+'),
            other => {
                out.push_str(&format!("%{other:02X}"));
            }
        }
    }
    out
}

pub fn evaluate_expression(expr: &str) -> Option<String> {
    let trimmed = expr.trim();
    if trimmed.is_empty() || !trimmed.chars().any(|c| c.is_ascii_digit()) {
        return None;
    }
    let mut parser = CalcParser::new(trimmed);
    let value = parser.parse_expr()?;
    parser.skip_ws();
    if parser.pos != parser.input.len() || !value.is_finite() {
        return None;
    }
    // Avoid echoing back a bare literal number as a calculation unless there was an operator.
    if !trimmed
        .chars()
        .any(|c| matches!(c, '+' | '-' | '*' | '/' | '^' | '%' | '(' | ')'))
        && trimmed.parse::<f64>().is_ok()
    {
        return None;
    }
    if (value - value.round()).abs() < 1e-10 && value.abs() < 1e15 {
        Some(format!("{}", value.round() as i64))
    } else {
        let formatted = format!("{value:.6}");
        Some(
            formatted
                .trim_end_matches('0')
                .trim_end_matches('.')
                .to_string(),
        )
    }
}

struct CalcParser<'a> {
    input: &'a [u8],
    pos: usize,
}

impl<'a> CalcParser<'a> {
    fn new(s: &'a str) -> Self {
        Self {
            input: s.as_bytes(),
            pos: 0,
        }
    }

    fn skip_ws(&mut self) {
        while self.pos < self.input.len() && self.input[self.pos].is_ascii_whitespace() {
            self.pos += 1;
        }
    }

    fn peek(&mut self) -> Option<u8> {
        self.skip_ws();
        self.input.get(self.pos).copied()
    }

    fn parse_expr(&mut self) -> Option<f64> {
        let mut left = self.parse_term()?;
        while let Some(op) = self.peek() {
            if op == b'+' || op == b'-' {
                self.pos += 1;
                let right = self.parse_term()?;
                left = if op == b'+' { left + right } else { left - right };
            } else {
                break;
            }
        }
        Some(left)
    }

    fn parse_term(&mut self) -> Option<f64> {
        let mut left = self.parse_power()?;
        while let Some(op) = self.peek() {
            if matches!(op, b'*' | b'/' | b'%') {
                self.pos += 1;
                let right = self.parse_power()?;
                left = match op {
                    b'*' => left * right,
                    b'/' => {
                        if right == 0.0 {
                            return None;
                        }
                        left / right
                    }
                    b'%' => left % right,
                    _ => unreachable!(),
                };
            } else {
                break;
            }
        }
        Some(left)
    }

    fn parse_power(&mut self) -> Option<f64> {
        let base = self.parse_unary()?;
        if self.peek() == Some(b'^') {
            self.pos += 1;
            let exp = self.parse_power()?;
            Some(base.powf(exp))
        } else {
            Some(base)
        }
    }

    fn parse_unary(&mut self) -> Option<f64> {
        match self.peek() {
            Some(b'-') => {
                self.pos += 1;
                Some(-self.parse_unary()?)
            }
            Some(b'+') => {
                self.pos += 1;
                self.parse_unary()
            }
            _ => self.parse_primary(),
        }
    }

    fn parse_primary(&mut self) -> Option<f64> {
        match self.peek()? {
            b'(' => {
                self.pos += 1;
                let val = self.parse_expr()?;
                if self.peek() != Some(b')') {
                    return None;
                }
                self.pos += 1;
                Some(val)
            }
            c if c.is_ascii_digit() || c == b'.' => {
                let start = self.pos;
                while self.pos < self.input.len()
                    && (self.input[self.pos].is_ascii_digit() || self.input[self.pos] == b'.')
                {
                    self.pos += 1;
                }
                let s = std::str::from_utf8(&self.input[start..self.pos]).ok()?;
                s.parse::<f64>().ok()
            }
            c if c.is_ascii_alphabetic() => {
                let start = self.pos;
                while self.pos < self.input.len() && self.input[self.pos].is_ascii_alphabetic() {
                    self.pos += 1;
                }
                let ident = std::str::from_utf8(&self.input[start..self.pos])
                    .ok()?
                    .to_ascii_lowercase();
                if ident == "pi" {
                    return Some(std::f64::consts::PI);
                }
                if ident == "e" {
                    return Some(std::f64::consts::E);
                }
                if self.peek() != Some(b'(') {
                    return None;
                }
                self.pos += 1;
                let arg = self.parse_expr()?;
                if self.peek() != Some(b')') {
                    return None;
                }
                self.pos += 1;
                match ident.as_str() {
                    "sqrt" => Some(arg.sqrt()),
                    "abs" => Some(arg.abs()),
                    "sin" => Some(arg.sin()),
                    "cos" => Some(arg.cos()),
                    "tan" => Some(arg.tan()),
                    "ln" => Some(arg.ln()),
                    "log" => Some(arg.log10()),
                    "round" => Some(arg.round()),
                    "floor" => Some(arg.floor()),
                    "ceil" => Some(arg.ceil()),
                    _ => None,
                }
            }
            _ => None,
        }
    }
}


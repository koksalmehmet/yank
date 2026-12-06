// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use crate::commands::{
    COMMAND_CATALOGUE, CommandId, PreferencesPageId, SETTING_INDEX,
};
use crate::config::{AppSortOrder, Settings};
use crate::storage::{ClipItem, ClipKind, ItemUsage, SnippetItem, format_compact_age};
use gtk4::gio;
use gtk4::prelude::*;
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};

const MAX_RESULTS_PER_GROUP: usize = 6;
const MAX_EMPTY_SUGGESTIONS: usize = 5;
const MAX_EMPTY_APPS: usize = 6;
const MAX_FILE_SCAN_PER_DIR: usize = 200;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PrefixMode {
    None,
    Snippets,
    Emoji,
    Calculator,
    Commands,
}

impl PrefixMode {
    pub fn pill_label(self) -> Option<&'static str> {
        match self {
            Self::None => None,
            Self::Snippets => Some("Snippets"),
            Self::Emoji => Some("Emoji"),
            Self::Calculator => Some("Calculator"),
            Self::Commands => Some("Commands"),
        }
    }

    pub fn parse(raw: &str) -> (Self, &str) {
        if let Some(rest) = raw.strip_prefix(';') {
            (Self::Snippets, rest.trim_start())
        } else if let Some(rest) = raw.strip_prefix(':') {
            (Self::Emoji, rest.trim_start())
        } else if let Some(rest) = raw.strip_prefix('=') {
            (Self::Calculator, rest.trim_start())
        } else if let Some(rest) = raw.strip_prefix('>') {
            (Self::Commands, rest.trim_start())
        } else {
            (Self::None, raw.trim())
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ResultGroup {
    TopHit,
    Suggestions,
    Pinned,
    Clips,
    Applications,
    Files,
    Snippets,
    Commands,
    Settings,
    Calculator,
    Emoji,
    WebSearch,
}

impl ResultGroup {
    pub fn title(self) -> &'static str {
        match self {
            Self::TopHit => "",
            Self::Suggestions => "Suggestions",
            Self::Pinned => "Pinned",
            Self::Clips => "Clips",
            Self::Applications => "Applications",
            Self::Files => "Files",
            Self::Snippets => "Snippets",
            Self::Commands => "Commands",
            Self::Settings => "Settings",
            Self::Calculator => "Calculator",
            Self::Emoji => "Emoji",
            Self::WebSearch => "",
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
    OpenPreference { page: PreferencesPageId },
    WebSearch { url: String },
}

#[derive(Debug, Clone)]
pub enum RowIcon {
    None,
    Gio(gio::Icon),
    Named(String),
    ColorSwatch(String),
    Emoji(String),
}

#[derive(Debug, Clone)]
pub struct LauncherItem {
    pub item_key: String,
    pub group: ResultGroup,
    pub title: String,
    pub secondary: String,
    pub icon: RowIcon,
    pub action: LauncherAction,
    pub score: i32,
    pub primary_verb: &'static str,
    pub pinned: bool,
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

pub fn query_launcher(
    raw_query: &str,
    settings: &Settings,
    apps: &[DesktopAppEntry],
    clips: &[ClipItem],
    snippets: &[SnippetItem],
    usage_rows: &[ItemUsage],
) -> (PrefixMode, Vec<LauncherItem>) {
    let usage_map: HashMap<&str, &ItemUsage> = usage_rows
        .iter()
        .map(|u| (u.item_key.as_str(), u))
        .collect();
    let (mode, query) = PrefixMode::parse(raw_query);

    match mode {
        PrefixMode::Snippets => (mode, build_snippet_results(query, snippets, &usage_map)),
        PrefixMode::Emoji => (mode, build_emoji_results(query)),
        PrefixMode::Calculator => (mode, build_calculator_results(query)),
        PrefixMode::Commands => (mode, build_command_results(query, settings, &usage_map)),
        PrefixMode::None => {
            if query.is_empty() {
                (
                    mode,
                    build_unfolded_default_results(settings, apps, clips, snippets, &usage_map),
                )
            } else {
                (
                    mode,
                    build_unified_search_results(query, settings, apps, clips, snippets, &usage_map),
                )
            }
        }
    }
}

fn build_unfolded_default_results(
    settings: &Settings,
    apps: &[DesktopAppEntry],
    clips: &[ClipItem],
    snippets: &[SnippetItem],
    usage: &HashMap<&str, &ItemUsage>,
) -> Vec<LauncherItem> {
    let mut out = Vec::new();

    for clip in clips.iter().filter(|c| c.pinned).take(3) {
        out.push(clip_to_item(clip, ResultGroup::Pinned, 1000));
    }
    for app in sorted_apps(apps, settings.app_sort, usage) {
        let key = format!("app:{}", app.desktop_id);
        if usage.get(key.as_str()).map(|u| u.pinned).unwrap_or(false) {
            out.push(app_to_item(app, ResultGroup::Pinned, 950, true));
        }
    }

    let mut suggested_count = 0usize;
    for clip in clips.iter().filter(|c| !c.pinned).take(3) {
        out.push(clip_to_item(clip, ResultGroup::Suggestions, 800));
        suggested_count += 1;
    }
    for snippet in snippets.iter().take(2) {
        if suggested_count >= MAX_EMPTY_SUGGESTIONS {
            break;
        }
        out.push(snippet_to_item(snippet, ResultGroup::Suggestions, 780, false));
        suggested_count += 1;
    }

    for spec in COMMAND_CATALOGUE
        .iter()
        .filter(|c| c.show_in_launcher)
        .take(4)
    {
        out.push(command_to_item(spec, settings, ResultGroup::Commands, 700));
    }

    if settings.search_apps {
        for app in sorted_apps(apps, settings.app_sort, usage)
            .into_iter()
            .take(MAX_EMPTY_APPS)
        {
            let key = format!("app:{}", app.desktop_id);
            let pinned = usage.get(key.as_str()).map(|u| u.pinned).unwrap_or(false);
            if !pinned {
                out.push(app_to_item(app, ResultGroup::Applications, 600, false));
            }
        }
    }

    out
}

fn build_unified_search_results(
    query: &str,
    settings: &Settings,
    apps: &[DesktopAppEntry],
    clips: &[ClipItem],
    snippets: &[SnippetItem],
    usage: &HashMap<&str, &ItemUsage>,
) -> Vec<LauncherItem> {
    let q_lower = query.to_ascii_lowercase();
    let mut candidates: Vec<LauncherItem> = Vec::new();

    if let Some(answer) = evaluate_expression(query) {
        candidates.push(LauncherItem {
            item_key: format!("calc:{query}"),
            group: ResultGroup::Calculator,
            title: answer.clone(),
            secondary: format!("= {query}"),
            icon: RowIcon::Named("accessories-calculator-symbolic".to_string()),
            action: LauncherAction::CopyText {
                text: answer.clone(),
                feedback: format!("Copied {answer}"),
            },
            score: 1200,
            primary_verb: "Copy",
            pinned: false,
        });
    }

    if settings.search_apps {
        let mut matched_apps: Vec<LauncherItem> = Vec::new();
        for app in sorted_apps(apps, settings.app_sort, usage) {
            let key = format!("app:{}", app.desktop_id);
            let u = usage.get(key.as_str()).copied();
            let mut score = match_score(&q_lower, &app.name, &[&app.description, &app.executable]);
            if let Some(u) = u {
                if let Some(alias) = &u.alias
                    && alias.eq_ignore_ascii_case(&q_lower)
                {
                    score = score.max(1500);
                }
                if u.top_hit_query.as_deref() == Some(q_lower.as_str()) {
                    score += 500;
                }
                if score > 0 {
                    score += (u.use_count.min(20) * 4) as i32;
                }
            }
            if score > 0 {
                let pinned = u.map(|item| item.pinned).unwrap_or(false);
                matched_apps.push(app_to_item(app, ResultGroup::Applications, score, pinned));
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
                matched_clips.push(clip_to_item(clip, ResultGroup::Clips, score));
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
        let mut matched_snippets: Vec<LauncherItem> = Vec::new();
        for snippet in snippets {
            let kw = snippet.keyword.as_deref().unwrap_or("");
            let score = match_score(&q_lower, &snippet.title, &[kw, &snippet.content]);
            if score > 0 {
                let key = format!("snippet:{}", snippet.id);
                let pinned = usage.get(key.as_str()).map(|u| u.pinned).unwrap_or(false);
                matched_snippets.push(snippet_to_item(snippet, ResultGroup::Snippets, score, pinned));
            }
        }
        matched_snippets.sort_by_key(|a| std::cmp::Reverse(a.score));
        candidates.extend(matched_snippets.into_iter().take(MAX_RESULTS_PER_GROUP));
    }

    let mut matched_cmds: Vec<LauncherItem> = Vec::new();
    for spec in COMMAND_CATALOGUE.iter().filter(|c| c.show_in_launcher) {
        let score = match_score(&q_lower, spec.title, spec.keywords);
        if score > 0 {
            matched_cmds.push(command_to_item(spec, settings, ResultGroup::Commands, score));
        }
    }
    matched_cmds.sort_by_key(|a| std::cmp::Reverse(a.score));
    candidates.extend(matched_cmds.into_iter().take(MAX_RESULTS_PER_GROUP));

    for entry in SETTING_INDEX {
        if entry.toggle_command == Some(CommandId::ToggleDarkAppearance) {
            continue;
        }
        let score = match_score(&q_lower, entry.title, entry.keywords);
        if score > 0 {
            candidates.push(LauncherItem {
                item_key: format!("setting:{}", entry.id),
                group: ResultGroup::Settings,
                title: entry.title.to_string(),
                secondary: format!("Yank setting · {}", entry.page.title()),
                icon: RowIcon::Named(entry.page.icon_name().to_string()),
                action: LauncherAction::OpenPreference { page: entry.page },
                score,
                primary_verb: "Open",
                pinned: false,
            });
        }
    }

    let mut out = Vec::new();
    if let Some((best_idx, _)) = candidates
        .iter()
        .enumerate()
        .max_by_key(|(_, item)| item.score)
    {
        let mut top = candidates.remove(best_idx);
        top.group = ResultGroup::TopHit;
        out.push(top);
    }

    let group_order = [
        ResultGroup::Calculator,
        ResultGroup::Clips,
        ResultGroup::Applications,
        ResultGroup::Files,
        ResultGroup::Snippets,
        ResultGroup::Commands,
        ResultGroup::Settings,
    ];
    for group in group_order {
        let mut group_items: Vec<LauncherItem> = candidates
            .iter()
            .filter(|c| c.group == group)
            .cloned()
            .collect();
        group_items.sort_by_key(|a| std::cmp::Reverse(a.score));
        out.extend(group_items);
    }

    let encoded_query = url_encode(query);
    let url = settings
        .web_search_url
        .replace("{query}", &encoded_query)
        .replace("%s", &encoded_query);
    out.push(LauncherItem {
        item_key: format!("web:{query}"),
        group: ResultGroup::WebSearch,
        title: format!("Search the web for \"{query}\""),
        secondary: "Web".to_string(),
        icon: RowIcon::Named("web-browser-symbolic".to_string()),
        action: LauncherAction::WebSearch { url },
        score: 0,
        primary_verb: "Search",
        pinned: false,
    });

    out
}

fn build_snippet_results(
    query: &str,
    snippets: &[SnippetItem],
    usage: &HashMap<&str, &ItemUsage>,
) -> Vec<LauncherItem> {
    let q_lower = query.to_ascii_lowercase();
    let mut items: Vec<LauncherItem> = snippets
        .iter()
        .filter_map(|s| {
            let score = if q_lower.is_empty() {
                500
            } else {
                let kw = s.keyword.as_deref().unwrap_or("");
                match_score(&q_lower, &s.title, &[kw, &s.content])
            };
            if score > 0 {
                let key = format!("snippet:{}", s.id);
                let pinned = usage.get(key.as_str()).map(|u| u.pinned).unwrap_or(false);
                let mut item = snippet_to_item(s, ResultGroup::Snippets, score, pinned);
                item.icon = RowIcon::None;
                Some(item)
            } else {
                None
            }
        })
        .collect();
    items.sort_by_key(|a| std::cmp::Reverse(a.score));
    items.push(LauncherItem {
        item_key: "cmd:new-snippet".to_string(),
        group: ResultGroup::Commands,
        title: "New snippet".to_string(),
        secondary: "Create snippet".to_string(),
        icon: RowIcon::Named("list-add-symbolic".to_string()),
        action: LauncherAction::RunCommand {
            command: CommandId::NewSnippet,
        },
        score: 10,
        primary_verb: "Create",
        pinned: false,
    });
    items
}

fn build_emoji_results(query: &str) -> Vec<LauncherItem> {
    let q_lower = query.to_ascii_lowercase();
    EMOJI_TABLE
        .iter()
        .filter_map(|(glyph, name, keywords)| {
            let score = if q_lower.is_empty() {
                500
            } else {
                match_score(&q_lower, name, keywords)
            };
            if score > 0 {
                Some(LauncherItem {
                    item_key: format!("emoji:{name}"),
                    group: ResultGroup::Emoji,
                    title: (*name).to_string(),
                    secondary: keywords.first().copied().unwrap_or("").to_string(),
                    icon: RowIcon::Emoji((*glyph).to_string()),
                    action: LauncherAction::CopyText {
                        text: (*glyph).to_string(),
                        feedback: format!("Copied {glyph}"),
                    },
                    score,
                    primary_verb: "Copy",
                    pinned: false,
                })
            } else {
                None
            }
        })
        .take(20)
        .collect()
}

fn build_calculator_results(query: &str) -> Vec<LauncherItem> {
    if query.is_empty() {
        return vec![LauncherItem {
            item_key: "calc:hint".to_string(),
            group: ResultGroup::Calculator,
            title: "Type an expression, like 1280 * 1.21".to_string(),
            secondary: "Calculator".to_string(),
            icon: RowIcon::Named("accessories-calculator-symbolic".to_string()),
            action: LauncherAction::CopyText {
                text: String::new(),
                feedback: "Type a math expression".to_string(),
            },
            score: 100,
            primary_verb: "Copy",
            pinned: false,
        }];
    }
    match evaluate_expression(query) {
        Some(answer) => vec![LauncherItem {
            item_key: format!("calc:{query}"),
            group: ResultGroup::Calculator,
            title: answer.clone(),
            secondary: format!("= {query}"),
            icon: RowIcon::Named("accessories-calculator-symbolic".to_string()),
            action: LauncherAction::CopyText {
                text: answer.clone(),
                feedback: format!("Copied {answer}"),
            },
            score: 1000,
            primary_verb: "Copy",
            pinned: false,
        }],
        None => vec![LauncherItem {
            item_key: "calc:invalid".to_string(),
            group: ResultGroup::Calculator,
            title: format!("Keep typing: {query}"),
            secondary: "Calculator".to_string(),
            icon: RowIcon::Named("accessories-calculator-symbolic".to_string()),
            action: LauncherAction::CopyText {
                text: query.to_string(),
                feedback: "Expression incomplete".to_string(),
            },
            score: 100,
            primary_verb: "Copy",
            pinned: false,
        }],
    }
}

fn build_command_results(
    query: &str,
    settings: &Settings,
    usage: &HashMap<&str, &ItemUsage>,
) -> Vec<LauncherItem> {
    let q_lower = query.to_ascii_lowercase();
    let mut items: Vec<LauncherItem> = COMMAND_CATALOGUE
        .iter()
        .filter(|spec| spec.show_in_launcher)
        .filter_map(|spec| {
            let mut score = if q_lower.is_empty() {
                500
            } else {
                match_score(&q_lower, spec.title, spec.keywords)
            };
            if let Some(u) = usage.get(format!("cmd:{:?}", spec.id).as_str())
                && score > 0
            {
                score += (u.use_count.min(20) * 3) as i32;
            }
            if score > 0 {
                Some(command_to_item(spec, settings, ResultGroup::Commands, score))
            } else {
                None
            }
        })
        .collect();
    items.sort_by_key(|a| std::cmp::Reverse(a.score));
    items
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
            let pinned = usage.get(key.as_str()).map(|u| u.pinned).unwrap_or(false);
            if let Some(u) = usage.get(key.as_str())
                && u.top_hit_query.as_deref() == Some(q_lower)
            {
                score += 500;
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
                icon,
                action: LauncherAction::OpenFile { path },
                score,
                primary_verb: "Open",
                pinned,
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

fn app_to_item(
    app: &DesktopAppEntry,
    group: ResultGroup,
    score: i32,
    pinned: bool,
) -> LauncherItem {
    let icon = match &app.icon {
        Some(gicon) => RowIcon::Gio(gicon.clone()),
        None => RowIcon::Named("application-x-executable".to_string()),
    };
    LauncherItem {
        item_key: format!("app:{}", app.desktop_id),
        group,
        title: app.name.clone(),
        secondary: "Applications".to_string(),
        icon,
        action: LauncherAction::LaunchApp {
            desktop_id: app.desktop_id.clone(),
        },
        score,
        primary_verb: "Open",
        pinned,
    }
}

fn clip_to_item(clip: &ClipItem, group: ResultGroup, score: i32) -> LauncherItem {
    let icon = if let Some(swatch) = clip.swatch_color() {
        RowIcon::ColorSwatch(swatch)
    } else {
        let name = match clip.kind {
            ClipKind::Link => "web-browser-symbolic",
            ClipKind::Code => "utilities-terminal-symbolic",
            ClipKind::Image => "image-x-generic-symbolic",
            _ => "edit-paste-symbolic",
        };
        RowIcon::Named(name.to_string())
    };
    let age = format_compact_age(clip.timestamp_ms);
    let secondary = match &clip.source_app {
        Some(app) if !app.is_empty() => format!("{app} · {age}"),
        _ => age,
    };
    LauncherItem {
        item_key: format!("clip:{}", clip.id),
        group,
        title: clip.display_title(),
        secondary,
        icon,
        action: LauncherAction::PasteClip {
            clip_id: clip.id.clone(),
            text: clip.text_content.clone(),
        },
        score,
        primary_verb: "Copy",
        pinned: clip.pinned,
    }
}

fn snippet_to_item(
    snippet: &SnippetItem,
    group: ResultGroup,
    score: i32,
    pinned: bool,
) -> LauncherItem {
    LauncherItem {
        item_key: format!("snippet:{}", snippet.id),
        group,
        title: snippet.title.clone(),
        secondary: match &snippet.keyword {
            Some(kw) if !kw.is_empty() => format!(";{kw}"),
            _ => "Snippet".to_string(),
        },
        icon: RowIcon::Named("text-x-generic-symbolic".to_string()),
        action: LauncherAction::CopySnippet {
            content: snippet.content.clone(),
        },
        score,
        primary_verb: "Copy",
        pinned,
    }
}

fn command_to_item(
    spec: &crate::commands::CommandSpec,
    settings: &Settings,
    group: ResultGroup,
    score: i32,
) -> LauncherItem {
    let (secondary, primary_verb) = match spec.id {
        CommandId::ToggleDarkAppearance => {
            let is_dark = matches!(settings.appearance, crate::config::AppearanceMode::Dark);
            if is_dark {
                ("Yank setting · On".to_string(), "Turn off")
            } else {
                ("Yank setting · Off".to_string(), "Turn on")
            }
        }
        CommandId::TogglePauseCapture => {
            if settings.capture_paused {
                ("Capture is paused".to_string(), "Resume")
            } else {
                ("Yank command".to_string(), "Pause")
            }
        }
        _ => (spec.subtitle.to_string(), "Run"),
    };
    LauncherItem {
        item_key: format!("cmd:{:?}", spec.id),
        group,
        title: spec.title.to_string(),
        secondary,
        icon: RowIcon::Named(spec.icon_name.to_string()),
        action: LauncherAction::RunCommand { command: spec.id },
        score,
        primary_verb,
        pinned: false,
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

const EMOJI_TABLE: &[(&str, &str, &[&str])] = &[
    ("👍", "Thumbs up", &["ok", "yes", "approve", "good"]),
    ("👎", "Thumbs down", &["no", "bad", "reject"]),
    ("🎉", "Party popper", &["celebrate", "tada", "hooray"]),
    ("🚀", "Rocket", &["launch", "ship", "fast", "deploy"]),
    ("🔥", "Fire", &["hot", "lit", "flame"]),
    ("✨", "Sparkles", &["magic", "shine", "new"]),
    ("❤️", "Red heart", &["love", "heart", "like"]),
    ("😊", "Smiling face", &["smile", "happy", "blush"]),
    ("😂", "Face with tears of joy", &["laugh", "lol", "funny"]),
    ("🤔", "Thinking face", &["think", "hmm", "wonder"]),
    ("🙌", "Raising hands", &["yay", "celebrate", "praise"]),
    ("👏", "Clapping hands", &["clap", "applause", "bravo"]),
    ("🙏", "Folded hands", &["thanks", "please", "pray"]),
    ("👋", "Waving hand", &["wave", "hello", "hi", "bye"]),
    ("✅", "Check mark", &["done", "yes", "tick", "complete"]),
    ("❌", "Cross mark", &["no", "cancel", "wrong", "delete"]),
    ("⚠️", "Warning", &["alert", "caution", "warn"]),
    ("💡", "Light bulb", &["idea", "tip", "bright"]),
    ("📌", "Pushpin", &["pin", "bookmark", "save"]),
    ("📋", "Clipboard", &["copy", "paste", "notes"]),
    ("📎", "Paperclip", &["attach", "file", "link"]),
    ("🔒", "Locked", &["lock", "secure", "private", "password"]),
    ("🔑", "Key", &["key", "secret", "unlock", "recovery"]),
    ("📅", "Calendar", &["date", "schedule", "meeting"]),
    ("⏰", "Alarm clock", &["time", "timer", "reminder"]),
    ("☕", "Hot beverage", &["coffee", "tea", "break"]),
    ("🛠️", "Hammer and wrench", &["tools", "build", "fix"]),
    ("🐛", "Bug", &["bug", "issue", "debug"]),
    ("📦", "Package", &["box", "release", "ship"]),
    ("🌍", "Globe", &["world", "web", "earth", "internet"]),
];

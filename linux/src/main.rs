// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

// Allow rustc to compute nested async sync request layouts.
#![recursion_limit = "256"]

mod agent_cli;
mod atspi;
mod audio;
mod app;
mod calendar;
mod capture;
mod cards;
mod clipboard;
mod commands;
mod config;
mod keep_awake;
mod lan;
mod launcher_engine;
mod digest;
mod library_ai;
mod meeting;
mod link_clean;
mod portal;
mod provider;
mod read_aloud;
mod readable;
mod source_watch;
mod speech;
mod speech_text;
mod storage;
mod sync;
mod theme;
mod typing;
mod ui;
mod wayland_clipboard;
mod window_layout;

fn main() -> gtk4::glib::ExitCode {
    app::run_application()
}

// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

mod agent_cli;
mod app;
mod capture;
mod cards;
mod clipboard;
mod commands;
mod config;
mod keep_awake;
mod launcher_engine;
mod library_ai;
mod link_clean;
mod portal;
mod readable;
mod source_watch;
mod storage;
mod sync;
mod theme;
mod ui;
mod wayland_clipboard;
mod window_layout;

fn main() -> gtk4::glib::ExitCode {
    app::run_application()
}

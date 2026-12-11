// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! Keeping the computer awake for an hour, until the person turns it off, or until a program they pick ends.
//! Keeping it awake for agents is in `keep_awake.rs` and `toggle_keep_awake`.

use super::*;
use crate::ui::program_picker::choose_program;

const NO_PROGRAMS: &str = "No running programs found";
const SECONDS_PER_HOUR: u64 = 60 * SECONDS_PER_MINUTE;
const ONE_HOUR: Duration = Duration::from_secs(SECONDS_PER_HOUR);

/// A hold that is running: the computer is awake until `task` ends or is stopped.
pub(super) struct AwakeHold {
    /// Whether it lasts until the person turns it off, and not until a program ends.
    indefinite: bool,
    task: tokio::task::JoinHandle<()>,
}

impl AppContext {
    /// Keeps the computer awake for an hour.
    pub(super) fn keep_awake_for_one_hour(&self) {
        self.release_awake_hold();
        self.start_awake_hold(keep_awake::Until::After(ONE_HOUR));
        self.tell("Keeping this computer awake for 1 hour");
    }

    /// Keeps the computer awake until the person runs the command again.
    pub(super) fn toggle_awake_indefinitely(&self) {
        if self.release_awake_hold() == Some(true) {
            self.tell("This computer can sleep again");
            return;
        }
        self.start_awake_hold(keep_awake::Until::TurnedOff);
        self.tell("Keeping this computer awake until you turn it off");
    }

    /// Lets the person pick a running program and keeps the computer awake until it ends.
    pub(super) fn keep_awake_until_program_ends(&self) {
        let ctx = self.clone();
        self.run_background(
            async { tokio::task::spawn_blocking(keep_awake::running_programs).await.unwrap_or_default() },
            move |programs| {
                if programs.is_empty() {
                    ctx.tell(NO_PROGRAMS);
                    ctx.hide_panel();
                    return;
                }
                let parent = ctx.active_parent_widget();
                let chooser = ctx.clone();
                choose_program(parent.as_ref(), programs, move |picked| {
                    if let Some(program) = picked {
                        let name = program.name.clone();
                        chooser.release_awake_hold();
                        chooser.start_awake_hold(keep_awake::Until::ProgramEnds(program));
                        chooser.tell(&format!("Keeping this computer awake until {name} ends"));
                    }
                    chooser.hide_panel();
                });
            },
        );
    }

    /// Stops the hold that is running. Returns whether it was one without an end, or `None` when none was running.
    fn release_awake_hold(&self) -> Option<bool> {
        let hold = self.awake_hold.borrow_mut().take()?;
        let running = !hold.task.is_finished();
        hold.task.abort();
        running.then_some(hold.indefinite)
    }

    fn start_awake_hold(&self, until: keep_awake::Until) {
        let indefinite = matches!(until, keep_awake::Until::TurnedOff);
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let task = self.runtime.spawn(keep_awake::hold(until, tx));
        *self.awake_hold.borrow_mut() = Some(AwakeHold { indefinite, task });
        let ctx = self.clone();
        glib::spawn_future_local(async move {
            while let Some(event) = rx.recv().await {
                ctx.on_keep_awake_event(event);
            }
        });
    }
}

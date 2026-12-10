// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! The daily digest: a notification at the chosen time that opens the "This morning" rows, and the command that
//! shows them any time.

use super::*;
use crate::config::ResurfacedShown;
use crate::digest::{self, Digest, MINUTES_PER_HOUR};
use crate::meeting::MILLIS_PER_SECOND;
use std::collections::HashSet;

const DIGEST_NOTIFICATION: &str = "digest";
const SHOW_DIGEST_ACTION: &str = "show-digest";
const CHECK_SECONDS: u32 = 60;
/// A digest still comes when the computer was off at the chosen time, until this long after it.
const LATE_WINDOW_MINUTES: i64 = 6 * MINUTES_PER_HOUR;
const DAY_FORMAT: &str = "%F";
/// How many of the newest clips are looked through for what was copied today.
const CLIPS_LOOKED_THROUGH: usize = 200;

impl AppContext {
    /// Adds the action the notification presses and starts watching the clock. Run once at start.
    pub fn start_digest(&self) {
        let show = gio::SimpleAction::new(SHOW_DIGEST_ACTION, None);
        let ctx = self.clone();
        show.connect_activate(move |_, _| ctx.open_digest());
        self.app.add_action(&show);

        let ctx = self.clone();
        glib::timeout_add_seconds_local(CHECK_SECONDS, move || {
            ctx.offer_digest_if_due();
            glib::ControlFlow::Continue
        });
    }

    pub fn build_digest(&self) -> Digest {
        let saved = self.storage.borrow().live_saved().unwrap_or_else(|err| {
            eprintln!("yank: could not read Saved for the digest: {err}");
            Vec::new()
        });
        let notices = self.storage.borrow().live_notices().unwrap_or_else(|err| {
            eprintln!("yank: could not read the notices for the digest: {err}");
            Vec::new()
        });
        let today = glib::DateTime::now_local().ok().and_then(|now| now.format(DAY_FORMAT).ok()).unwrap_or_default();
        let shown = self.settings.borrow().resurfaced_shown.clone();
        digest::build(&saved, &notices, &self.copied_today(), now_millis(), &shown, today.as_str())
    }

    /// The text of the clips copied since this morning began.
    fn copied_today(&self) -> Vec<String> {
        let now = match glib::DateTime::now_local() {
            Ok(now) => now,
            Err(err) => {
                eprintln!("yank: could not read the local time for the digest: {err}");
                return Vec::new();
            }
        };
        let midnight = match glib::DateTime::from_local(now.year(), now.month(), now.day_of_month(), 0, 0, 0.0) {
            Ok(midnight) => midnight,
            Err(err) => {
                eprintln!("yank: could not find this morning for the digest: {err}");
                return Vec::new();
            }
        };
        let since_ms = midnight.to_unix() * MILLIS_PER_SECOND;
        match self.storage.borrow().list_live_clips_page(CLIPS_LOOKED_THROUGH, 0) {
            Ok((clips, _)) => clips
                .into_iter()
                .filter(|clip| clip.timestamp_ms >= since_ms)
                .filter_map(|clip| clip.text_content)
                .collect(),
            Err(err) => {
                eprintln!("yank: could not read the clips for the digest: {err}");
                Vec::new()
            }
        }
    }

    /// The digest for the top of the panel: when the person asked for it, or when it is on and its time has come.
    pub fn digest_for_panel(&self, asked_for: bool) -> Option<Digest> {
        (asked_for || self.digest_time_has_come()).then(|| self.build_digest())
    }

    fn digest_time_has_come(&self) -> bool {
        let setting = self.storage.borrow().synced_fields().digest();
        let Ok(now) = glib::DateTime::now_local() else {
            return false;
        };
        setting.enabled && i64::from(now.hour()) * MINUTES_PER_HOUR + i64::from(now.minute()) >= setting.minutes
    }

    pub fn open_digest(&self) {
        self.app.withdraw_notification(DIGEST_NOTIFICATION);
        if let Some(panel) = self.panel.borrow().as_ref() {
            panel.open_digest();
        }
    }

    fn offer_digest_if_due(&self) {
        let setting = self.storage.borrow().synced_fields().digest();
        if !setting.enabled {
            return;
        }
        let Ok(now) = glib::DateTime::now_local() else {
            return;
        };
        let Ok(today) = now.format(DAY_FORMAT) else {
            return;
        };
        if self.settings.borrow().last_digest_day == today.as_str() {
            return;
        }
        let minutes_since = i64::from(now.hour()) * MINUTES_PER_HOUR + i64::from(now.minute()) - setting.minutes;
        if !(0..LATE_WINDOW_MINUTES).contains(&minutes_since) {
            return;
        }
        let today = today.to_string();
        let digest = self.build_digest();
        let live_ids: Option<HashSet<String>> =
            self.storage.borrow().live_saved().ok().map(|saved| saved.into_iter().map(|record| record.id).collect());
        self.update_settings(|settings| {
            settings.last_digest_day = today.clone();
            for item in &digest.resurfaced {
                settings
                    .resurfaced_shown
                    .insert(item.id.clone(), ResurfacedShown { stage: item.stage, day: today.clone() });
            }
            if let Some(live) = &live_ids {
                settings.resurfaced_shown.retain(|id, _| live.contains(id));
            }
        });
        if digest.is_empty() {
            return;
        }
        let note = gio::Notification::new("This morning");
        note.set_body(Some(&digest.summary()));
        note.set_default_action(&format!("app.{SHOW_DIGEST_ACTION}"));
        self.app.send_notification(Some(DIGEST_NOTIFICATION), &note);
    }
}

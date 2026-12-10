// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! The daily digest: a notification at the chosen time that opens the "This morning" rows, and the command that
//! shows them any time.

use super::*;
use crate::digest::{self, Digest, MINUTES_PER_HOUR};
use crate::meeting::MILLIS_PER_SECOND;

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
        digest::build(&saved, &notices, &self.copied_today(), now_millis())
    }

    /// The text of the clips copied since this morning began.
    fn copied_today(&self) -> Vec<String> {
        let Ok(now) = glib::DateTime::now_local() else {
            return Vec::new();
        };
        let Ok(midnight) = glib::DateTime::from_local(now.year(), now.month(), now.day_of_month(), 0, 0, 0.0) else {
            return Vec::new();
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
        self.update_settings(|settings| settings.last_digest_day = today);
        let digest = self.build_digest();
        if digest.is_empty() {
            return;
        }
        let note = gio::Notification::new("This morning");
        note.set_body(Some(&digest.summary()));
        note.set_default_action(&format!("app.{SHOW_DIGEST_ACTION}"));
        self.app.send_notification(Some(DIGEST_NOTIFICATION), &note);
    }
}

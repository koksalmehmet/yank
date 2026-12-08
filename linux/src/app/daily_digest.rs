// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! The daily digest: a notification at the chosen time that opens the card, and the command that opens it any time.

use super::*;
use crate::digest::{self, Digest};

const DIGEST_NOTIFICATION: &str = "digest";
const SHOW_DIGEST_ACTION: &str = "show-digest";
const CHECK_SECONDS: u32 = 60;
const MINUTES_PER_HOUR: i64 = 60;
/// A digest still comes when the computer was off at the chosen time, until this long after it.
const LATE_WINDOW_MINUTES: i64 = 6 * MINUTES_PER_HOUR;
const DAY_FORMAT: &str = "%F";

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
        digest::build(&saved, &notices, now_millis())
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
        let note = gio::Notification::new("Yank, today");
        note.set_body(Some(&digest.summary()));
        note.set_default_action(&format!("app.{SHOW_DIGEST_ACTION}"));
        self.app.send_notification(Some(DIGEST_NOTIFICATION), &note);
    }
}

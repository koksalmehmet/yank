// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! Commands that act on the clipboard: paste the newest clip as plain text, and empty the clipboard after a while.

use super::*;
use crate::clipboard::PASTE_DELAY_MS;
use crate::storage::ClipKind;

/// How long the clipboard stays when the person chose no time to empty it after a copy.
const DEFAULT_EMPTY_SECONDS: u32 = 60;
const NO_CLIP_YET: &str = "There is no clip to paste yet";
const NEWEST_IS_PICTURE: &str = "The newest clip is a picture, not text";
const NEWEST_NOT_READ: &str = "Could not read the newest clip";
const NOT_COPIED: &str = "Could not copy the clip";
const COPIED_PLAIN: &str = "Copied as plain text. Press Ctrl+V";

impl AppContext {
    /// Pastes the newest clip as plain text, whatever "paste plain by default" says. Without the panel in front,
    /// or a tool that presses the keys, the text is copied and the person pastes it.
    pub(super) fn paste_newest_as_plain_text(&self) {
        let clip = match self.storage.borrow().latest_live_clip() {
            Ok(Some(clip)) => clip,
            Ok(None) => {
                self.tell(NO_CLIP_YET);
                return;
            }
            Err(err) => {
                eprintln!("yank: could not read the newest clip: {err}");
                self.tell(NEWEST_NOT_READ);
                return;
            }
        };
        if clip.kind == ClipKind::Image {
            self.tell(NEWEST_IS_PICTURE);
            return;
        }
        if !self.clipboard.copy_clip(&clip, true) {
            self.tell(NOT_COPIED);
            return;
        }
        if self.active_parent_widget().is_some() && self.clipboard.can_auto_paste() {
            let ctx = self.clone();
            glib::timeout_add_local_once(Duration::from_millis(PASTE_DELAY_MS), move || {
                if !ctx.clipboard.send_paste_keystroke() {
                    ctx.tell(COPIED_PLAIN);
                }
            });
        } else {
            self.tell(COPIED_PLAIN);
        }
    }

    /// Empties the clipboard after the time the person chose for it, or a minute when they chose none.
    pub(super) fn empty_clipboard_later(&self) {
        let seconds = self
            .storage
            .borrow()
            .synced_fields()
            .auto_clear_seconds()
            .unwrap_or(DEFAULT_EMPTY_SECONDS);
        self.clipboard.empty_after(Duration::from_secs(u64::from(seconds)));
        self.tell(&format!("The clipboard will be emptied in {seconds} seconds"));
    }
}

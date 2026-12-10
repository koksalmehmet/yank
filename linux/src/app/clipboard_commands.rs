// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! Commands that act on the clipboard: paste the newest clip as plain text, and empty the clipboard after a while.

use super::*;
use crate::clipboard::PASTE_DELAY_MS;
use crate::storage::ClipKind;

/// A command run from its key waits for the keys to come up before the paste is pressed, so that they do not mix.
const KEY_RELEASE_PASTE_DELAY_MS: u64 = 350;
/// How long the clipboard stays after "Empty the clipboard in 1 minute".
const EMPTY_LATER_SECONDS: u64 = 60;
const NO_CLIP_YET: &str = "There is no clip to paste yet";
const NEWEST_IS_PICTURE: &str = "The newest clip is a picture, not text";
const NEWEST_NOT_READ: &str = "Could not read the newest clip";
const NOT_COPIED: &str = "Could not copy the clip";
const COPIED_PLAIN: &str = "Copied as plain text. Press Ctrl+V";

impl AppContext {
    /// Pastes the newest clip as plain text, whatever "paste plain by default" says, from the panel or from its key.
    /// Without a tool that presses the keys, the text is copied and the person pastes it.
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
        if self.clipboard.can_auto_paste() {
            let ctx = self.clone();
            let delay = if self.active_parent_widget().is_some() { PASTE_DELAY_MS } else { KEY_RELEASE_PASTE_DELAY_MS };
            glib::timeout_add_local_once(Duration::from_millis(delay), move || {
                if !ctx.clipboard.send_paste_keystroke() {
                    ctx.tell(COPIED_PLAIN);
                }
            });
        } else {
            self.tell(COPIED_PLAIN);
        }
    }

    /// Empties the clipboard in a minute.
    pub(super) fn empty_clipboard_later(&self) {
        self.clipboard.empty_after(Duration::from_secs(EMPTY_LATER_SECONDS));
        self.tell("The clipboard will be emptied in 1 minute");
    }
}

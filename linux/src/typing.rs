// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! Typing text where the cursor is, through the RemoteDesktop portal. The portal asks the person once; the token it
//! gives back lets later starts go without asking.

use ashpd::desktop::remote_desktop::{DeviceType, KeyState, RemoteDesktop, SelectDevicesOptions};
use ashpd::desktop::{PersistMode, Session};

/// Keysyms for the keys that are not characters. See `X11/keysymdef.h`.
const KEYSYM_RETURN: i32 = 0xff0d;
const KEYSYM_TAB: i32 = 0xff09;
/// A character above Latin-1 has the keysym of its code point plus this.
const KEYSYM_UNICODE_BASE: i32 = 0x0100_0000;
const LATIN1_LIMIT: u32 = 0x100;
const FIRST_PRINTABLE: u32 = 0x20;
const DELETE: u32 = 0x7f;
const FIRST_LATIN1_PRINTABLE: u32 = 0xa0;
const NO_TYPING: &str = "Typing is not allowed. Allow it in the system's prompt.";

pub struct Typist {
    remote: RemoteDesktop,
    session: Session<RemoteDesktop>,
}

impl Typist {
    /// Asks the portal for the keyboard. Returns the typist and the token that lets the next start skip the prompt.
    pub async fn open(restore_token: Option<&str>) -> Result<(Self, Option<String>), String> {
        let remote = RemoteDesktop::new().await.map_err(unavailable)?;
        let session = remote.create_session(Default::default()).await.map_err(unavailable)?;
        let options = SelectDevicesOptions::default()
            .set_devices(DeviceType::KEYBOARD)
            .set_persist_mode(PersistMode::ExplicitlyRevoked)
            .set_restore_token(restore_token);
        remote
            .select_devices(&session, options)
            .await
            .map_err(unavailable)?
            .response()
            .map_err(unavailable)?;
        let selected = remote
            .start(&session, None, Default::default())
            .await
            .map_err(unavailable)?
            .response()
            .map_err(|err| {
                eprintln!("yank: the typing prompt was not accepted: {err}");
                NO_TYPING.to_string()
            })?;
        if !selected.devices().contains(DeviceType::KEYBOARD) {
            return Err(NO_TYPING.to_string());
        }
        let token = selected.restore_token().map(str::to_string);
        Ok((Self { remote, session }, token))
    }

    /// Types the text, a key press and release for each character.
    pub async fn type_text(&self, text: &str) -> Result<(), String> {
        for c in text.chars() {
            let Some(keysym) = keysym_for(c) else {
                continue;
            };
            for state in [KeyState::Pressed, KeyState::Released] {
                self.remote
                    .notify_keyboard_keysym(&self.session, keysym, state, Default::default())
                    .await
                    .map_err(|err| {
                        eprintln!("yank: could not type: {err}");
                        "Could not type the text".to_string()
                    })?;
            }
        }
        Ok(())
    }
}

fn unavailable(err: ashpd::Error) -> String {
    eprintln!("yank: the typing portal is not available: {err}");
    "This desktop cannot type for Yank".to_string()
}

fn keysym_for(c: char) -> Option<i32> {
    match c {
        '\n' => Some(KEYSYM_RETURN),
        '\t' => Some(KEYSYM_TAB),
        _ => {
            let code = c as u32;
            if code < FIRST_PRINTABLE || code == DELETE || (DELETE < code && code < FIRST_LATIN1_PRINTABLE) {
                None
            } else if code < LATIN1_LIMIT {
                i32::try_from(code).ok()
            } else {
                i32::try_from(code).ok().map(|code| KEYSYM_UNICODE_BASE + code)
            }
        }
    }
}

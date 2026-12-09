// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! The Settings group that turns the daily digest on and sets its time. The digest itself is the "This morning"
//! rows at the top of the panel.

use crate::app::AppContext;
use crate::digest::MINUTES_PER_HOUR;
use crate::sync::fields::DIGEST;
use crate::ui::SettingsDialogExt;
use gtk4::prelude::*;
use libadwaita as adw;
use libadwaita::prelude::*;
use std::rc::Rc;

const LAST_HOUR: f64 = 23.0;
const LAST_MINUTE: f64 = 59.0;
const SAVE_FAILED: &str = "Could not save the setting";

/// The Settings group: whether "This morning" shows in the panel, and when it comes.
pub fn digest_group(ctx: &AppContext, dialog: &adw::Dialog) -> adw::PreferencesGroup {
    let setting = ctx.storage.borrow().synced_fields().digest();
    let group = adw::PreferencesGroup::builder().title("Daily digest").build();
    let enabled = adw::SwitchRow::builder()
        .title("Show each morning")
        .subtitle("Agent runs that ended, open to-dos from meetings, and a few saved things to revisit.")
        .active(setting.enabled)
        .build();
    let hour = adw::SpinRow::with_range(0.0, LAST_HOUR, 1.0);
    hour.set_title("Hour");
    hour.set_value((setting.minutes / MINUTES_PER_HOUR) as f64);
    let minute = adw::SpinRow::with_range(0.0, LAST_MINUTE, 1.0);
    minute.set_title("Minute");
    minute.set_value((setting.minutes % MINUTES_PER_HOUR) as f64);
    group.add(&enabled);
    group.add(&hour);
    group.add(&minute);

    let write = {
        let ctx = ctx.clone();
        let dialog = dialog.downgrade();
        let enabled = enabled.clone();
        let hour = hour.clone();
        let minute = minute.clone();
        Rc::new(move || {
            let minutes = hour.value() as i64 * MINUTES_PER_HOUR + minute.value() as i64;
            let value = serde_json::json!({ "enabled": enabled.is_active(), "minutes": minutes });
            if !ctx.set_synced_field(DIGEST, value)
                && let Some(dialog) = dialog.upgrade()
            {
                dialog.add_toast(adw::Toast::new(SAVE_FAILED));
            }
        })
    };
    {
        let write = write.clone();
        enabled.connect_active_notify(move |_| write());
    }
    {
        let write = write.clone();
        hour.connect_value_notify(move |_| write());
    }
    minute.connect_value_notify(move |_| write());
    group
}

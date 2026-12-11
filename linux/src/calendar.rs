// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! The title of the calendar event happening at a moment, read from Evolution Data Server over D-Bus. GNOME
//! Calendar, Online Accounts and Thunderbird keep their calendars there. Nothing is written, and when the
//! server is not on the bus there is no title.

use std::time::Duration;
use zbus::fdo::{DBusProxy, ObjectManagerProxy};
use zbus::{Connection, Proxy};

const SOURCES_PREFIX: &str = "org.gnome.evolution.dataserver.Sources";
const CALENDAR_PREFIX: &str = "org.gnome.evolution.dataserver.Calendar";
const SOURCE_MANAGER_PATH: &str = "/org/gnome/evolution/dataserver/SourceManager";
const FACTORY_PATH: &str = "/org/gnome/evolution/dataserver/CalendarFactory";
const SOURCE_INTERFACE: &str = "org.gnome.evolution.dataserver.Source";
const FACTORY_INTERFACE: &str = "org.gnome.evolution.dataserver.CalendarFactory";
const CALENDAR_INTERFACE: &str = "org.gnome.evolution.dataserver.Calendar";
const CALENDAR_GROUP: &str = "[Calendar]";
const DISABLED_LINE: &str = "Enabled=false";
const ALL_DAY_START: &str = "DTSTART;VALUE=DATE:";
const SUMMARY_KEY: &str = "SUMMARY";
const TIME_FORMAT: &str = "%Y%m%dT%H%M%SZ";
/// A calendar that does not answer in this time is left out, so that ending a meeting never waits on it.
const LOOKUP_TIMEOUT: Duration = Duration::from_secs(5);
const MAX_CALENDARS: usize = 24;
const WINDOW_SECONDS: i64 = 1;

/// The title of an event that is on at `at_ms`, or `None`.
pub async fn event_title_at(at_ms: i64) -> Option<String> {
    match tokio::time::timeout(LOOKUP_TIMEOUT, lookup(at_ms)).await {
        Ok(Ok(title)) => title,
        Ok(Err(err)) => {
            eprintln!("yank: could not read the calendar: {err}");
            None
        }
        Err(_) => {
            eprintln!("yank: the calendar did not answer in time");
            None
        }
    }
}

/// The service name with the highest version number that starts with `prefix`, for example `...Calendar8`.
fn versioned(names: &[String], prefix: &str) -> Option<String> {
    names
        .iter()
        .filter_map(|name| {
            let version = name.strip_prefix(prefix)?;
            let number: u32 = version.parse().ok()?;
            Some((number, name.clone()))
        })
        .max_by_key(|(number, _)| *number)
        .map(|(_, name)| name)
}

fn time_range(at_ms: i64) -> Option<String> {
    let start = gtk4::glib::DateTime::from_unix_utc(at_ms / 1000).ok()?.format(TIME_FORMAT).ok()?;
    let end = gtk4::glib::DateTime::from_unix_utc(at_ms / 1000 + WINDOW_SECONDS).ok()?.format(TIME_FORMAT).ok()?;
    Some(format!("(occur-in-time-range? (make-time \"{start}\") (make-time \"{end}\"))"))
}

async fn lookup(at_ms: i64) -> zbus::Result<Option<String>> {
    let Some(range) = time_range(at_ms) else {
        return Ok(None);
    };
    let connection = Connection::session().await?;
    let bus = DBusProxy::new(&connection).await?;
    let mut names: Vec<String> = bus.list_names().await?.iter().map(|name| name.to_string()).collect();
    names.extend(bus.list_activatable_names().await?.iter().map(|name| name.to_string()));
    let (Some(sources), Some(calendars)) = (versioned(&names, SOURCES_PREFIX), versioned(&names, CALENDAR_PREFIX))
    else {
        return Ok(None);
    };

    let manager = ObjectManagerProxy::builder(&connection)
        .destination(sources)?
        .path(SOURCE_MANAGER_PATH)?
        .build()
        .await?;
    let mut uids = Vec::new();
    for interfaces in manager.get_managed_objects().await?.values() {
        let Some((_, properties)) = interfaces.iter().find(|(name, _)| name.as_str() == SOURCE_INTERFACE) else {
            continue;
        };
        let uid = properties.get("UID").and_then(|value| value.downcast_ref::<&str>().ok());
        let data = properties.get("Data").and_then(|value| value.downcast_ref::<&str>().ok());
        if let (Some(uid), Some(data)) = (uid, data)
            && data.lines().any(|line| line.trim() == CALENDAR_GROUP)
            && !data.lines().any(|line| line.trim() == DISABLED_LINE)
        {
            uids.push(uid.to_string());
        }
    }

    let factory = Proxy::new(&connection, calendars.as_str(), FACTORY_PATH, FACTORY_INTERFACE).await?;
    for uid in uids.iter().take(MAX_CALENDARS) {
        let (path, service): (String, String) = factory.call("OpenCalendar", &(uid.as_str(),)).await?;
        let calendar = Proxy::new(&connection, service, path, CALENDAR_INTERFACE).await?;
        calendar.call_method("Open", &()).await?;
        let events: Vec<String> = calendar.call("GetObjectList", &(range.as_str(),)).await?;
        if let Some(title) = events.iter().find_map(|event| title_of(event)) {
            return Ok(Some(title));
        }
    }
    Ok(None)
}

/// The summary of a timed event in iCalendar text. An all-day event is not what a meeting is.
fn title_of(event: &str) -> Option<String> {
    if event.lines().any(|line| line.starts_with(ALL_DAY_START)) {
        return None;
    }
    event.lines().find_map(|line| {
        let rest = line.strip_prefix(SUMMARY_KEY)?;
        let (parameters, value) = rest.split_once(':')?;
        if !parameters.is_empty() && !parameters.starts_with(';') {
            return None;
        }
        let title = value
            .replace("\\n", " ")
            .replace("\\,", ",")
            .replace("\\;", ";")
            .replace("\\\\", "\\")
            .trim()
            .to_string();
        (!title.is_empty()).then_some(title)
    })
}

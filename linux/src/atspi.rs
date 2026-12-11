// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! Reads the address of the page in the browser window in front, and whether the keyboard is in a password field,
//! through AT-SPI, the accessibility bus every Linux desktop offers. Firefox and Chromium show their address bar
//! there once accessibility is on. Nothing is written and accessibility is not switched on from here: when it is
//! off, there is no address and no field is known.
//!
//! The field that has the keyboard is followed through the bus's focus events, so that it is known at once even in
//! a browser page, which is too large to search. Only a kind of field known to be safe is answered as "not a
//! password field". When the field is not known, or is of another kind, the answer is "unknown".

use crate::sync::saved::is_web_address;
use futures_util::StreamExt;
use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, MutexGuard, PoisonError};
use std::time::Duration;
use zbus::proxy::CacheProperties;
use zbus::zvariant::OwnedValue;
use zbus::{Connection, MatchRule, MessageStream, Proxy};

const BUS_SERVICE: &str = "org.a11y.Bus";
const BUS_PATH: &str = "/org/a11y/bus";
const REGISTRY_SERVICE: &str = "org.a11y.atspi.Registry";
const ROOT_PATH: &str = "/org/a11y/atspi/accessible/root";
const REGISTRY_PATH: &str = "/org/a11y/atspi/registry";
const REGISTRY_INTERFACE: &str = "org.a11y.atspi.Registry";
const ACCESSIBLE: &str = "org.a11y.atspi.Accessible";
const OBJECT_EVENTS: &str = "org.a11y.atspi.Event.Object";
const STATE_CHANGED: &str = "StateChanged";
/// The events a toolkit sends when an element gains or loses the keyboard, and when a window becomes the one in
/// front, with the state name each carries.
const FOCUS_EVENT: &str = "object:state-changed:focused";
const ACTIVE_EVENT: &str = "object:state-changed:active";
/// The name of a state, which is the first argument of a state change.
const FOCUSED_STATE: &str = "focused";
const ACTIVE_STATE: &str = "active";
const TEXT: &str = "org.a11y.atspi.Text";
/// The roles of a text box, and of the page inside a browser window, whose contents are not searched.
const ROLE_TEXT: u32 = 61;
const ROLE_EDITBAR: u32 = 77;
const ROLE_ENTRY: u32 = 79;
const ROLE_DOCUMENT_FRAME: u32 = 82;
const ROLE_DOCUMENT_WEB: u32 = 95;
const ROLE_PASSWORD_TEXT: u32 = 40;
/// The bits of the first state word that say a window is the active one, and that an element has the keyboard.
const STATE_ACTIVE_BIT: u32 = 1 << 1;
const STATE_FOCUSED_BIT: u32 = 1 << 12;
/// The roles of a field that is known not to hide what is typed into it. A field of any other role, such as a page,
/// a terminal or something not named, may be asking for a secret.
const PLAIN_TEXT_ROLES: [u32; 3] = [ROLE_TEXT, ROLE_EDITBAR, ROLE_ENTRY];
/// How long to wait before following the focus again after the accessibility bus failed or went away, and the
/// longest that wait grows to.
const FIRST_RETRY_DELAY: Duration = Duration::from_secs(5);
const LONGEST_RETRY_DELAY: Duration = Duration::from_secs(300);
const BROWSERS: [&str; 10] = [
    "firefox", "chrom", "brave", "edge", "vivaldi", "opera", "librewolf", "zen", "waterfox", "epiphany",
];
const ADDRESS_BAR_WORDS: [&str; 4] = ["address", "url", "location", "search or enter"];
const WHOLE_TEXT_END: i32 = -1;
/// A lookup that takes longer is given up, so that the Save key never feels stuck.
const LOOKUP_TIMEOUT: Duration = Duration::from_secs(3);
const NODE_BUDGET: usize = 1_500;
const MAX_DEPTH: usize = 14;
const HTTPS: &str = "https://";

/// The address of the page in the browser window in front, or `None`.
pub async fn focused_browser_address() -> Option<String> {
    match tokio::time::timeout(LOOKUP_TIMEOUT, find_address()).await {
        Ok(Ok(address)) => address,
        Ok(Err(err)) => {
            eprintln!("yank: could not read the browser's address through accessibility: {err}");
            None
        }
        Err(_) => {
            eprintln!("yank: reading the browser's address took too long");
            None
        }
    }
}

/// What has the keyboard.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FocusedField {
    Password,
    /// A plain text box.
    Other,
    /// Accessibility did not say, in time or at all, or it named something that may hide what is typed.
    Unknown,
}

/// What the keyboard is in. A field is `Other` only when accessibility named it and it is a plain text box.
pub async fn focused_field() -> FocusedField {
    match tokio::time::timeout(LOOKUP_TIMEOUT, find_focused_role()).await {
        Ok(Ok(Some(ROLE_PASSWORD_TEXT))) => FocusedField::Password,
        Ok(Ok(Some(role))) if PLAIN_TEXT_ROLES.contains(&role) => FocusedField::Other,
        Ok(Ok(Some(role))) => {
            eprintln!("yank: the thing that has the keyboard (accessibility role {role}) is not known to be a plain text box");
            FocusedField::Unknown
        }
        Ok(Ok(None)) => {
            eprintln!("yank: accessibility did not say which field has the keyboard");
            FocusedField::Unknown
        }
        Ok(Err(err)) => {
            eprintln!("yank: could not read the focused field through accessibility: {err}");
            FocusedField::Unknown
        }
        Err(_) => {
            eprintln!("yank: reading the focused field took too long");
            FocusedField::Unknown
        }
    }
}

/// An element by the bus name of its program and its path.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Element {
    service: String,
    path: String,
}

/// What the events have said so far: the element that has the keyboard in its window, and the window in front.
#[derive(Debug, Clone)]
struct Followed {
    focused: Option<Element>,
    active_window: Option<Element>,
}

static FOLLOWED: Mutex<Followed> = Mutex::new(Followed { focused: None, active_window: None });
static FOLLOWING: AtomicBool = AtomicBool::new(false);

fn followed() -> MutexGuard<'static, Followed> {
    FOLLOWED.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Follows which element has the keyboard and which window is in front. When the accessibility bus is not there yet,
/// refuses the request or goes away, it tries again after a wait that grows. Does nothing when that is already being
/// done.
pub async fn follow_focus() {
    if FOLLOWING.swap(true, Ordering::SeqCst) {
        return;
    }
    let mut delay = FIRST_RETRY_DELAY;
    loop {
        let started = tokio::time::Instant::now();
        match watch_focus().await {
            Ok(()) => eprintln!("yank: the accessibility bus stopped sending events"),
            Err(err) => eprintln!("yank: could not follow the focused field through accessibility: {err}"),
        }
        *followed() = Followed { focused: None, active_window: None };
        // A watch that ran for a good while was healthy, so the next failure starts the waits from the beginning.
        if started.elapsed() >= LONGEST_RETRY_DELAY {
            delay = FIRST_RETRY_DELAY;
        }
        tokio::time::sleep(delay).await;
        delay = (delay * 2).min(LONGEST_RETRY_DELAY);
    }
}

/// The match rule for the events that tell a state with the given name was gained or lost. The bus is asked for
/// these only, so that the many other state changes are not queued here.
fn state_rule(state: &'static str) -> zbus::Result<MatchRule<'static>> {
    Ok(MatchRule::builder()
        .msg_type(zbus::message::Type::Signal)
        .interface(OBJECT_EVENTS)?
        .member(STATE_CHANGED)?
        .arg(0, state)?
        .build())
}

async fn watch_focus() -> zbus::Result<()> {
    let bus = accessibility_bus().await?;
    let focus = MessageStream::for_match_rule(state_rule(FOCUSED_STATE)?, &bus, None).await?;
    let active = MessageStream::for_match_rule(state_rule(ACTIVE_STATE)?, &bus, None).await?;
    let mut events = futures_util::stream::select(focus, active);
    let registry = node(&bus, REGISTRY_SERVICE, REGISTRY_PATH, REGISTRY_INTERFACE).await?;
    for event in [FOCUS_EVENT, ACTIVE_EVENT] {
        let _: () = registry.call("RegisterEvent", &(event, Vec::<&str>::new(), "")).await?;
    }
    // One app that does not answer must not stop the events from being followed.
    match tokio::time::timeout(LOOKUP_TIMEOUT, seed_followed(&bus)).await {
        Ok(Ok(())) => {}
        Ok(Err(err)) => eprintln!("yank: could not read which field has the keyboard at start: {err}"),
        Err(_) => eprintln!("yank: reading which field has the keyboard at start took too long"),
    }
    while let Some(event) = events.next().await {
        note_event(&event?);
    }
    Ok(())
}

/// Reads which element has the keyboard once, for a window that was already in front before any event was sent.
/// Does not replace what events have already said.
async fn seed_followed(bus: &Connection) -> zbus::Result<()> {
    for window in active_windows(bus).await? {
        if let Some((element, _)) = focused_in(bus, &window.service, &window.path).await {
            let mut seen = followed();
            if seen.focused.is_none() && seen.active_window.is_none() {
                *seen = Followed { focused: Some(element), active_window: Some(window) };
            }
            return Ok(());
        }
    }
    Ok(())
}

/// Remembers the element or window a state event is about when it gained the state, and forgets it when it lost it.
fn note_event(event: &zbus::Message) {
    let header = event.header();
    let (Some(sender), Some(path)) = (header.sender(), header.path()) else {
        return;
    };
    let Ok((state, gained, _, _, _)) =
        event.body().deserialize::<(String, i32, i32, OwnedValue, HashMap<String, OwnedValue>)>()
    else {
        return;
    };
    let element = Element { service: sender.to_string(), path: path.to_string() };
    let mut seen = followed();
    let slot = match state.as_str() {
        FOCUSED_STATE => &mut seen.focused,
        ACTIVE_STATE => &mut seen.active_window,
        _ => return,
    };
    if gained != 0 {
        *slot = Some(element);
    } else if slot.as_ref() == Some(&element) {
        *slot = None;
    }
}

/// A connection to the accessibility bus, which has an address of its own.
async fn accessibility_bus() -> zbus::Result<Connection> {
    let session = Connection::session().await?;
    let locator = node(&session, BUS_SERVICE, BUS_PATH, BUS_SERVICE).await?;
    let address: String = locator.call("GetAddress", &()).await?;
    zbus::connection::Builder::address(address.as_str())?.build().await
}

async fn node(connection: &Connection, service: &str, path: &str, interface: &'static str) -> zbus::Result<Proxy<'static>> {
    zbus::proxy::Builder::new(connection)
        .destination(service.to_owned())?
        .path(path.to_owned())?
        .interface(interface)?
        .cache_properties(CacheProperties::No)
        .build()
        .await
}

async fn children(accessible: &Proxy<'_>) -> zbus::Result<Vec<(String, zbus::zvariant::OwnedObjectPath)>> {
    accessible.call("GetChildren", &()).await
}

async fn find_address() -> zbus::Result<Option<String>> {
    let bus = accessibility_bus().await?;

    let root = node(&bus, REGISTRY_SERVICE, ROOT_PATH, ACCESSIBLE).await?;
    for (service, path) in children(&root).await? {
        let application = node(&bus, &service, path.as_str(), ACCESSIBLE).await?;
        let name: String = application.get_property("Name").await?;
        let name = name.to_lowercase();
        if !BROWSERS.iter().any(|browser| name.contains(browser)) {
            continue;
        }
        for (window_service, window_path) in children(&application).await? {
            let window = node(&bus, &window_service, window_path.as_str(), ACCESSIBLE).await?;
            let states: Vec<u32> = window.call("GetState", &()).await?;
            if states.first().is_some_and(|word| word & STATE_ACTIVE_BIT != 0)
                && let Some(address) = search_window(&bus, &window_service, window_path.as_str()).await?
            {
                return Ok(Some(address));
            }
        }
    }
    Ok(None)
}

/// The role of the element that has the keyboard: the one the focus events named, or else the one found by looking
/// through the window in front. `None` when neither says.
async fn find_focused_role() -> zbus::Result<Option<u32>> {
    let bus = accessibility_bus().await?;
    let seen = (*followed()).clone();
    if let Some(element) = seen.focused
        && seen.active_window.is_some_and(|window| window.service == element.service)
        && let Ok(accessible) = node(&bus, &element.service, &element.path, ACCESSIBLE).await
        && let Some(role) = role_if_focused(&accessible).await
    {
        return Ok(Some(role));
    }

    for window in active_windows(&bus).await? {
        if let Some((_, role)) = focused_in(&bus, &window.service, &window.path).await {
            return Ok(Some(role));
        }
    }
    Ok(None)
}

/// The windows that are the one in front of their program. A program or window that cannot be read is passed over.
async fn active_windows(bus: &Connection) -> zbus::Result<Vec<Element>> {
    let root = node(bus, REGISTRY_SERVICE, ROOT_PATH, ACCESSIBLE).await?;
    let mut windows = Vec::new();
    for (service, path) in children(&root).await? {
        let Ok(application) = node(bus, &service, path.as_str(), ACCESSIBLE).await else {
            continue;
        };
        let Ok(found) = children(&application).await else {
            continue;
        };
        for (window_service, window_path) in found {
            let Ok(window) = node(bus, &window_service, window_path.as_str(), ACCESSIBLE).await else {
                continue;
            };
            let states: Result<Vec<u32>, zbus::Error> = window.call("GetState", &()).await;
            if states.is_ok_and(|words| words.first().is_some_and(|word| word & STATE_ACTIVE_BIT != 0)) {
                windows.push(Element { service: window_service, path: window_path.to_string() });
            }
        }
    }
    Ok(windows)
}

/// The role of an element, when it has the keyboard. `None` when it does not, or is gone.
async fn role_if_focused(accessible: &Proxy<'_>) -> Option<u32> {
    let states: Vec<u32> = accessible.call("GetState", &()).await.ok()?;
    if !states.first().is_some_and(|word| word & STATE_FOCUSED_BIT != 0) {
        return None;
    }
    accessible.call("GetRole", &()).await.ok()
}

/// Looks through a window, level by level, for the element that has the keyboard, and returns it with its role. An
/// element that cannot be read is passed over. `None` when the search ends without finding it, which includes the
/// limits below being reached.
async fn focused_in(bus: &Connection, service: &str, path: &str) -> Option<(Element, u32)> {
    let mut queue = VecDeque::from([(service.to_string(), path.to_string(), 0_usize)]);
    let mut visited = 0_usize;
    while let Some((service, path, depth)) = queue.pop_front() {
        visited += 1;
        if visited > NODE_BUDGET {
            break;
        }
        let Ok(accessible) = node(bus, &service, &path, ACCESSIBLE).await else {
            continue;
        };
        if let Some(role) = role_if_focused(&accessible).await {
            return Some((Element { service, path }, role));
        }
        if depth < MAX_DEPTH
            && let Ok(found) = children(&accessible).await
        {
            for (child_service, child_path) in found {
                queue.push_back((child_service, child_path.to_string(), depth + 1));
            }
        }
    }
    None
}

/// Looks through a window, level by level, for its address bar, and reads what it holds.
async fn search_window(bus: &Connection, service: &str, path: &str) -> zbus::Result<Option<String>> {
    let mut queue = VecDeque::from([(service.to_string(), path.to_string(), 0_usize)]);
    let mut visited = 0_usize;
    while let Some((service, path, depth)) = queue.pop_front() {
        visited += 1;
        if visited > NODE_BUDGET {
            break;
        }
        let accessible = node(bus, &service, &path, ACCESSIBLE).await?;
        let role: u32 = accessible.call("GetRole", &()).await?;
        if matches!(role, ROLE_ENTRY | ROLE_EDITBAR) {
            let label: String = accessible.get_property("Name").await?;
            let label = label.to_lowercase();
            if ADDRESS_BAR_WORDS.iter().any(|word| label.contains(word)) {
                let text = node(bus, &service, &path, TEXT).await?;
                let value: String = text.call("GetText", &(0_i32, WHOLE_TEXT_END)).await?;
                if let Some(address) = as_address(value.trim()) {
                    return Ok(Some(address));
                }
            }
        }
        if depth < MAX_DEPTH && !matches!(role, ROLE_DOCUMENT_FRAME | ROLE_DOCUMENT_WEB) {
            for (child_service, child_path) in children(&accessible).await? {
                queue.push_back((child_service, child_path.to_string(), depth + 1));
            }
        }
    }
    Ok(None)
}

/// A web address as the address bar shows it. Browsers hide the scheme, so a bare host and path get `https://`.
fn as_address(shown: &str) -> Option<String> {
    if is_web_address(shown) {
        return Some(shown.to_string());
    }
    let looks_like_host = !shown.contains(char::is_whitespace) && shown.contains('.');
    let with_scheme = format!("{HTTPS}{shown}");
    (looks_like_host && is_web_address(&with_scheme)).then_some(with_scheme)
}

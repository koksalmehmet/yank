// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! Reads the address of the page in the browser window in front, and whether the keyboard is in a password field,
//! through AT-SPI, the accessibility bus every Linux desktop offers. Firefox and Chromium show their address bar
//! there once accessibility is on. Nothing is written and accessibility is not switched on from here: when it is
//! off, there is no address and no field is known.

use crate::sync::saved::is_web_address;
use std::collections::VecDeque;
use std::time::Duration;
use zbus::proxy::CacheProperties;
use zbus::{Connection, Proxy};

const BUS_SERVICE: &str = "org.a11y.Bus";
const BUS_PATH: &str = "/org/a11y/bus";
const REGISTRY_SERVICE: &str = "org.a11y.atspi.Registry";
const ROOT_PATH: &str = "/org/a11y/atspi/accessible/root";
const ACCESSIBLE: &str = "org.a11y.atspi.Accessible";
const TEXT: &str = "org.a11y.atspi.Text";
/// The roles of a single-line text box, and of the page inside a browser window, whose contents are not searched.
const ROLE_EDITBAR: u32 = 77;
const ROLE_ENTRY: u32 = 79;
const ROLE_DOCUMENT_FRAME: u32 = 82;
const ROLE_DOCUMENT_WEB: u32 = 95;
const ROLE_PASSWORD_TEXT: u32 = 40;
/// The bits of the first state word that say a window is the active one, and that an element has the keyboard.
const STATE_ACTIVE_BIT: u32 = 1 << 1;
const STATE_FOCUSED_BIT: u32 = 1 << 12;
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

/// Whether the keyboard is in a password field. `false` when it is not, and when accessibility does not say.
pub async fn focus_is_password() -> bool {
    match tokio::time::timeout(LOOKUP_TIMEOUT, find_focused_role()).await {
        Ok(Ok(role)) => role == Some(ROLE_PASSWORD_TEXT),
        Ok(Err(err)) => {
            eprintln!("yank: could not read the focused field through accessibility: {err}");
            false
        }
        Err(_) => {
            eprintln!("yank: reading the focused field took too long");
            false
        }
    }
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
    let session = Connection::session().await?;
    let locator = node(&session, BUS_SERVICE, BUS_PATH, BUS_SERVICE).await?;
    let address: String = locator.call("GetAddress", &()).await?;
    let bus = zbus::connection::Builder::address(address.as_str())?.build().await?;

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

/// The role of the element that has the keyboard, in the window in front.
async fn find_focused_role() -> zbus::Result<Option<u32>> {
    let session = Connection::session().await?;
    let locator = node(&session, BUS_SERVICE, BUS_PATH, BUS_SERVICE).await?;
    let address: String = locator.call("GetAddress", &()).await?;
    let bus = zbus::connection::Builder::address(address.as_str())?.build().await?;

    let root = node(&bus, REGISTRY_SERVICE, ROOT_PATH, ACCESSIBLE).await?;
    for (service, path) in children(&root).await? {
        let application = node(&bus, &service, path.as_str(), ACCESSIBLE).await?;
        for (window_service, window_path) in children(&application).await? {
            let window = node(&bus, &window_service, window_path.as_str(), ACCESSIBLE).await?;
            let states: Vec<u32> = window.call("GetState", &()).await?;
            if states.first().is_some_and(|word| word & STATE_ACTIVE_BIT != 0)
                && let Some(role) = focused_role_in(&bus, &window_service, window_path.as_str()).await?
            {
                return Ok(Some(role));
            }
        }
    }
    Ok(None)
}

/// Looks through a window, level by level, for the element that has the keyboard, and returns its role.
async fn focused_role_in(bus: &Connection, service: &str, path: &str) -> zbus::Result<Option<u32>> {
    let mut queue = VecDeque::from([(service.to_string(), path.to_string(), 0_usize)]);
    let mut visited = 0_usize;
    while let Some((service, path, depth)) = queue.pop_front() {
        visited += 1;
        if visited > NODE_BUDGET {
            break;
        }
        let accessible = node(bus, &service, &path, ACCESSIBLE).await?;
        let states: Vec<u32> = accessible.call("GetState", &()).await?;
        if states.first().is_some_and(|word| word & STATE_FOCUSED_BIT != 0) {
            return Ok(Some(accessible.call("GetRole", &()).await?));
        }
        if depth < MAX_DEPTH {
            for (child_service, child_path) in children(&accessible).await? {
                queue.push_back((child_service, child_path.to_string(), depth + 1));
            }
        }
    }
    Ok(None)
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

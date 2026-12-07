// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! Strips tracking from a copied link by the rules of `docs/link-cleaning.json` (a copy is in `data/`): first it
//! unwraps redirect links of known hosts, then it removes the tracking parameters.

use serde::Deserialize;
use std::sync::OnceLock;
use url::Url;

const RULES_JSON: &str = include_str!("../data/link-cleaning.json");
const MAX_UNWRAPS: usize = 5;

#[derive(Deserialize)]
struct Rules {
    parameters: Parameters,
    wrappers: Vec<Wrapper>,
}

#[derive(Deserialize)]
struct Parameters {
    all: Names,
    hosts: Vec<HostNames>,
}

#[derive(Deserialize)]
struct Names {
    names: Vec<String>,
    prefixes: Vec<String>,
}

#[derive(Deserialize)]
struct HostNames {
    hosts: Vec<String>,
    names: Vec<String>,
    prefixes: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Wrapper {
    hosts: Vec<String>,
    path_prefix: String,
    parameters: Vec<String>,
}

fn rules() -> Option<&'static Rules> {
    static RULES: OnceLock<Option<Rules>> = OnceLock::new();
    RULES
        .get_or_init(|| match serde_json::from_str(RULES_JSON) {
            Ok(rules) => Some(rules),
            Err(err) => {
                eprintln!("yank: the link cleaning rules could not be read: {err}");
                None
            }
        })
        .as_ref()
}

/// The link without tracking, when the text is one http or https address and cleaning changes it.
pub fn clean(text: &str) -> Option<String> {
    let trimmed = text.trim();
    if trimmed.chars().any(char::is_whitespace) || !is_web_address(trimmed) {
        return None;
    }
    let rules = rules()?;
    let mut address = trimmed.to_string();
    for _ in 0..MAX_UNWRAPS {
        match unwrapped(rules, &address) {
            Some(inner) => address = inner,
            None => break,
        }
    }
    let cleaned = without_tracking(rules, &address)?;
    (cleaned != trimmed).then_some(cleaned)
}

fn is_web_address(text: &str) -> bool {
    Url::parse(text)
        .is_ok_and(|url| matches!(url.scheme(), "http" | "https") && url.host_str().is_some())
}

fn host_matches(host: &str, listed: &[String]) -> bool {
    listed
        .iter()
        .any(|entry| host == entry || host.strip_suffix(entry.as_str()).is_some_and(|rest| rest.ends_with('.')))
}

/// The address a redirect link points at, for a known host.
fn unwrapped(rules: &Rules, address: &str) -> Option<String> {
    let url = Url::parse(address).ok()?;
    let host = url.host_str()?.to_ascii_lowercase();
    let wrapper = rules
        .wrappers
        .iter()
        .find(|wrapper| host_matches(&host, &wrapper.hosts) && url.path().starts_with(&wrapper.path_prefix))?;
    let value = wrapper.parameters.iter().find_map(|name| {
        url.query_pairs()
            .find(|(key, _)| &**key == name.as_str())
            .map(|(_, value)| value.into_owned())
    })?;
    (!value.chars().any(char::is_whitespace) && is_web_address(&value)).then_some(value)
}

/// The address without its tracking parameters. The other parameters keep their order and their encoding.
fn without_tracking(rules: &Rules, address: &str) -> Option<String> {
    let host = Url::parse(address).ok()?.host_str()?.to_ascii_lowercase();
    let (without_fragment, fragment) = match address.split_once('#') {
        Some((head, fragment)) => (head, Some(fragment)),
        None => (address, None),
    };
    let (base, query) = match without_fragment.split_once('?') {
        Some((base, query)) => (base, Some(query)),
        None => (without_fragment, None),
    };
    let kept: Vec<&str> = query
        .unwrap_or("")
        .split('&')
        .filter(|piece| {
            let name = piece.split('=').next().unwrap_or("");
            !is_tracking(rules, &host, name)
        })
        .collect();
    let mut cleaned = base.to_string();
    if !kept.is_empty() {
        cleaned.push('?');
        cleaned.push_str(&kept.join("&"));
    }
    if let Some(fragment) = fragment {
        cleaned.push('#');
        cleaned.push_str(fragment);
    }
    Some(cleaned)
}

fn is_tracking(rules: &Rules, host: &str, name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    let listed = |names: &[String], prefixes: &[String]| {
        names.iter().any(|entry| entry.eq_ignore_ascii_case(&lower))
            || prefixes.iter().any(|prefix| lower.starts_with(&prefix.to_ascii_lowercase()))
    };
    listed(&rules.parameters.all.names, &rules.parameters.all.prefixes)
        || rules
            .parameters
            .hosts
            .iter()
            .any(|entry| host_matches(host, &entry.hosts) && listed(&entry.names, &entry.prefixes))
}

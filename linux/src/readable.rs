// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! Readable text from a web page, and the sentences of a text. The reader shows the text; read aloud and the
//! saved reading place count in the same sentences.

use std::ops::Range;

/// The words a person reads in a minute.
const WORDS_PER_MINUTE: usize = 200;
const MAX_TITLE_CHARS: usize = 256;
/// Tags whose content is never text a person reads.
const SKIPPED_TAGS: [&str; 10] = [
    "script", "style", "noscript", "template", "svg", "head", "nav", "footer", "aside", "form",
];
/// Tags that end a paragraph.
const BLOCK_TAGS: [&str; 20] = [
    "p", "div", "br", "h1", "h2", "h3", "h4", "h5", "h6", "li", "tr", "blockquote", "pre", "section", "article",
    "ul", "ol", "table", "header", "figcaption",
];
/// Where the page's own text is, best first. Without one, the whole body is read.
const CONTENT_TAGS: [&str; 2] = ["article", "main"];
const SENTENCE_ENDS: [char; 4] = ['.', '!', '?', '…'];
/// Marks that end a sentence with or without whitespace after them.
const FULL_WIDTH_ENDS: [char; 3] = ['。', '！', '？'];
const SENTENCE_CLOSERS: [char; 13] = ['"', '\'', ')', ']', '”', '’', '»', '」', '』', '）', '】', '〕', '》'];

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Readable {
    pub title: String,
    /// The paragraphs, a blank line between each.
    pub text: String,
}

/// The title and the text a person would read on the page.
pub fn extract(html: &str) -> Readable {
    let title = title_of(html);
    let scope = CONTENT_TAGS
        .iter()
        .find_map(|tag| inner_of(html, tag))
        .unwrap_or(html);
    Readable {
        title,
        text: text_of(scope),
    }
}

/// The reading time in minutes, at least one.
pub fn reading_minutes(text: &str) -> usize {
    (text.split_whitespace().count() / WORDS_PER_MINUTE).max(1)
}

/// The byte ranges of the sentences of `text`, by the one rule every platform follows (feature contract "Page
/// text and reading position"). A blank line splits paragraphs and a single line break inside one is a space.
pub fn sentences(text: &str) -> Vec<Range<usize>> {
    let mut found = Vec::new();
    for paragraph in paragraphs(text) {
        paragraph_sentences(&mut found, text, paragraph);
    }
    found
}

/// The byte ranges of the paragraphs: runs of lines that hold more than spaces and tabs. A line ends at "\n",
/// "\r\n" or "\r".
fn paragraphs(text: &str) -> Vec<Range<usize>> {
    let bytes = text.as_bytes();
    let mut lines = Vec::new();
    let mut line_start = 0;
    let mut at = 0;
    while at < bytes.len() {
        match bytes[at] {
            b'\n' => {
                lines.push(line_start..at);
                at += 1;
                line_start = at;
            }
            b'\r' => {
                lines.push(line_start..at);
                at += if bytes.get(at + 1) == Some(&b'\n') { 2 } else { 1 };
                line_start = at;
            }
            _ => at += 1,
        }
    }
    lines.push(line_start..bytes.len());
    let mut found: Vec<Range<usize>> = Vec::new();
    let mut open: Option<Range<usize>> = None;
    for line in lines {
        if text[line.clone()].chars().all(|c| c == ' ' || c == '\t') {
            found.extend(open.take());
        } else {
            open = Some(open.map_or(line.clone(), |paragraph| paragraph.start..line.end));
        }
    }
    found.extend(open);
    found
}

/// Adds the sentences of one paragraph. One ends after a run of . ! ? … and the closing marks that follow it,
/// when whitespace or the paragraph's end comes next, and right after a run that holds 。！？ whatever follows.
fn paragraph_sentences(found: &mut Vec<Range<usize>>, text: &str, paragraph: Range<usize>) {
    let body = &text[paragraph.clone()];
    let mut start = 0;
    let mut chars = body.char_indices().peekable();
    while let Some((_, c)) = chars.next() {
        if !is_sentence_end(c) {
            continue;
        }
        let mut full_width = FULL_WIDTH_ENDS.contains(&c);
        while let Some(&(_, next)) = chars.peek().filter(|&&(_, next)| is_sentence_end(next)) {
            full_width |= FULL_WIDTH_ENDS.contains(&next);
            chars.next();
        }
        while chars.peek().is_some_and(|&(_, next)| SENTENCE_CLOSERS.contains(&next)) {
            chars.next();
        }
        if full_width || chars.peek().is_none_or(|&(_, next)| next.is_whitespace()) {
            let end = chars.peek().map_or(body.len(), |&(next, _)| next);
            push_trimmed(found, text, paragraph.start + start..paragraph.start + end);
            start = end;
        }
    }
    push_trimmed(found, text, paragraph.start + start..paragraph.end);
}

fn is_sentence_end(c: char) -> bool {
    SENTENCE_ENDS.contains(&c) || FULL_WIDTH_ENDS.contains(&c)
}

fn push_trimmed(found: &mut Vec<Range<usize>>, text: &str, range: Range<usize>) {
    let piece = &text[range.clone()];
    let trimmed = piece.trim();
    if trimmed.is_empty() {
        return;
    }
    let start = range.start + (piece.len() - piece.trim_start().len());
    found.push(start..start + trimmed.len());
}

fn title_of(html: &str) -> String {
    let raw = inner_of(html, "title")
        .map(decode_entities)
        .or_else(|| meta_content(html, "og:title"))
        .unwrap_or_default();
    collapse_whitespace(&raw).chars().take(MAX_TITLE_CHARS).collect()
}

/// The content of a `<meta property="…" content="…">` tag.
fn meta_content(html: &str, property: &str) -> Option<String> {
    let lower = html.to_ascii_lowercase();
    let mut from = 0;
    while let Some(found) = lower[from..].find("<meta") {
        let start = from + found;
        let end = lower[start..].find('>').map_or(lower.len(), |close| start + close);
        let tag = &html[start..end];
        if attribute(tag, "property").or_else(|| attribute(tag, "name")).as_deref() == Some(property)
            && let Some(content) = attribute(tag, "content")
        {
            return Some(decode_entities(&content));
        }
        from = end;
    }
    None
}

/// The value of one attribute inside a tag's text, or `None`.
fn attribute(tag: &str, name: &str) -> Option<String> {
    let lower = tag.to_ascii_lowercase();
    let mut from = 0;
    while let Some(found) = lower[from..].find(name) {
        let at = from + found;
        from = at + name.len();
        let before_ok = at == 0 || lower.as_bytes()[at - 1].is_ascii_whitespace();
        let rest = tag[at + name.len()..].trim_start();
        if !before_ok || !rest.starts_with('=') {
            continue;
        }
        let value = rest[1..].trim_start();
        let quote = value.chars().next()?;
        return if quote == '"' || quote == '\'' {
            let inner = &value[1..];
            inner.find(quote).map(|close| inner[..close].to_string())
        } else {
            let end = value.find(|c: char| c.is_whitespace() || c == '>').unwrap_or(value.len());
            Some(value[..end].to_string())
        };
    }
    None
}

/// What stands between the first `<tag>` and its closing tag, or `None` when the page has no such tag.
fn inner_of<'a>(html: &'a str, tag: &str) -> Option<&'a str> {
    let lower = html.to_ascii_lowercase();
    let open = format!("<{tag}");
    let mut from = 0;
    let start = loop {
        let at = from + lower[from..].find(&open)?;
        let after = lower.as_bytes().get(at + open.len()).copied();
        if after.is_some_and(|byte| byte == b'>' || byte == b'/' || byte.is_ascii_whitespace()) {
            break lower[at..].find('>').map(|close| at + close + 1)?;
        }
        from = at + open.len();
    };
    let end = lower[start..].find(&format!("</{tag}")).map_or(html.len(), |close| start + close);
    Some(&html[start..end])
}

fn text_of(html: &str) -> String {
    let mut paragraphs: Vec<String> = Vec::new();
    let mut current = String::new();
    let mut skipping: Option<String> = None;
    let mut rest = html;
    while !rest.is_empty() {
        let Some(open) = rest.find('<') else {
            if skipping.is_none() {
                current.push_str(&decode_entities(rest));
            }
            break;
        };
        if skipping.is_none() {
            current.push_str(&decode_entities(&rest[..open]));
        }
        rest = &rest[open..];
        if let Some(comment) = rest.strip_prefix("<!--") {
            rest = comment.find("-->").map_or("", |close| &comment[close + 3..]);
            continue;
        }
        let Some(close) = rest.find('>') else {
            break;
        };
        let tag_text = &rest[1..close];
        rest = &rest[close + 1..];
        let closing = tag_text.starts_with('/');
        let name: String = tag_text
            .trim_start_matches('/')
            .chars()
            .take_while(|c| c.is_ascii_alphanumeric())
            .collect::<String>()
            .to_ascii_lowercase();
        if let Some(skipped) = &skipping {
            if closing && *skipped == name {
                skipping = None;
            }
            continue;
        }
        if !closing && SKIPPED_TAGS.contains(&name.as_str()) && !tag_text.ends_with('/') {
            skipping = Some(name);
            continue;
        }
        if BLOCK_TAGS.contains(&name.as_str()) {
            push_paragraph(&mut paragraphs, &mut current);
        }
    }
    push_paragraph(&mut paragraphs, &mut current);
    paragraphs.join("\n\n")
}

fn push_paragraph(paragraphs: &mut Vec<String>, current: &mut String) {
    let paragraph = collapse_whitespace(current);
    current.clear();
    if !paragraph.is_empty() {
        paragraphs.push(paragraph);
    }
}

fn collapse_whitespace(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn decode_entities(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(amp) = rest.find('&') {
        out.push_str(&rest[..amp]);
        rest = &rest[amp..];
        let decoded = rest.find(';').filter(|&semi| semi <= 10).and_then(|semi| {
            entity(&rest[1..semi]).map(|c| (c, semi + 1))
        });
        match decoded {
            Some((c, used)) => {
                out.push(c);
                rest = &rest[used..];
            }
            None => {
                out.push('&');
                rest = &rest[1..];
            }
        }
    }
    out.push_str(rest);
    out
}

fn entity(name: &str) -> Option<char> {
    match name {
        "amp" => Some('&'),
        "lt" => Some('<'),
        "gt" => Some('>'),
        "quot" => Some('"'),
        "apos" => Some('\''),
        "nbsp" => Some(' '),
        "ndash" => Some('–'),
        "mdash" => Some('—'),
        "hellip" => Some('…'),
        "lsquo" => Some('‘'),
        "rsquo" => Some('’'),
        "ldquo" => Some('“'),
        "rdquo" => Some('”'),
        _ => {
            let number = name.strip_prefix('#')?;
            let code = match number.strip_prefix(['x', 'X']) {
                Some(hex) => u32::from_str_radix(hex, 16).ok()?,
                None => number.parse().ok()?,
            };
            char::from_u32(code)
        }
    }
}

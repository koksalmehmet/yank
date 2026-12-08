// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! The rule-based clean-up of dictated text: filler words, punctuation spoken as words, spacing, capitals, and the
//! person's own word replacements. The rules are English; text in any other language keeps its words as heard.

use crate::sync::fields::{WordReplacement, WritingStyle};

const FILLERS: [&str; 8] = ["um", "uh", "uhm", "umm", "er", "erm", "ah", "hmm"];
/// Words the concise style leaves out.
const HEDGES: [&str; 3] = ["basically", "actually", "literally"];
const MARKS: [char; 6] = [',', '.', '?', '!', ':', ';'];
const SENTENCE_ENDS: [char; 3] = ['.', '?', '!'];
/// Words a person says for a mark, longest first, and what they stand for.
const SPOKEN_MARKS: [(&[&str], &str); 10] = [
    (&["new", "paragraph"], "\n\n"),
    (&["exclamation", "mark"], "!"),
    (&["exclamation", "point"], "!"),
    (&["question", "mark"], "?"),
    (&["new", "line"], "\n"),
    (&["full", "stop"], "."),
    (&["semicolon"], ";"),
    (&["period"], "."),
    (&["comma"], ","),
    (&["colon"], ":"),
];

/// Cleans a dictation for the writing style of the app it goes into. `english` says whether the speech is English.
pub fn clean(text: &str, style: WritingStyle, english: bool) -> String {
    if style == WritingStyle::Verbatim || !english {
        return text.split_whitespace().collect::<Vec<_>>().join(" ");
    }
    let words: Vec<&str> = text.split_whitespace().collect();
    let mut pieces: Vec<String> = Vec::new();
    let mut at = 0;
    while at < words.len() {
        if let Some((mark, used)) = spoken_mark(&words[at..]) {
            pieces.push(mark.to_string());
            at += used;
            continue;
        }
        let bare = bare_word(words[at]);
        let dropped = FILLERS.contains(&bare.as_str()) || (style == WritingStyle::Concise && HEDGES.contains(&bare.as_str()));
        if !dropped {
            pieces.push(words[at].to_string());
        }
        at += 1;
    }
    let joined = join(&pieces);
    let capitalised = capitalise(&joined);
    if style != WritingStyle::Casual && capitalised.chars().last().is_some_and(char::is_alphanumeric) {
        return format!("{capitalised}.");
    }
    capitalised
}

/// Applies the person's replacements in list order: whole words, ignoring case in what is replaced.
pub fn replace(text: &str, replacements: &[WordReplacement]) -> String {
    let mut current = text.to_string();
    for replacement in replacements {
        current = replace_words(&current, &replacement.from, &replacement.to);
    }
    current
}

fn spoken_mark(words: &[&str]) -> Option<(&'static str, usize)> {
    SPOKEN_MARKS.iter().find_map(|(spoken, mark)| {
        let matches = words.len() >= spoken.len()
            && spoken.iter().zip(words).all(|(expected, heard)| bare_word(heard) == *expected);
        matches.then_some((*mark, spoken.len()))
    })
}

fn bare_word(word: &str) -> String {
    word.trim_matches(|c: char| !c.is_alphanumeric()).to_lowercase()
}

/// Puts the pieces together: a mark follows its word without a space, a line break stands alone.
fn join(pieces: &[String]) -> String {
    let mut out = String::new();
    for piece in pieces {
        let is_mark = piece.len() == 1 && piece.chars().all(|c| MARKS.contains(&c));
        let is_break = piece.starts_with('\n');
        if !(out.is_empty() || is_mark || is_break || out.ends_with('\n')) {
            out.push(' ');
        }
        out.push_str(piece);
    }
    out
}

fn capitalise(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut at_start = true;
    for c in text.chars() {
        if at_start && c.is_alphabetic() {
            out.extend(c.to_uppercase());
            at_start = false;
            continue;
        }
        if !c.is_whitespace() {
            at_start = false;
        }
        if SENTENCE_ENDS.contains(&c) || c == '\n' {
            at_start = true;
        }
        out.push(c);
    }
    out
}

fn replace_words(text: &str, from: &str, to: &str) -> String {
    let source: Vec<char> = text.chars().collect();
    let wanted: Vec<char> = from.chars().flat_map(char::to_lowercase).collect();
    if wanted.is_empty() {
        return text.to_string();
    }
    let lowered: Vec<char> = source.iter().map(|c| c.to_lowercase().next().unwrap_or(*c)).collect();
    // Lowercasing one character can give several; then positions no longer line up and the text is left alone.
    if lowered.len() != source.len() || wanted.len() != from.chars().count() {
        return text.to_string();
    }
    let mut out = String::with_capacity(text.len());
    let mut at = 0;
    while at < source.len() {
        let ends = at + wanted.len();
        let whole = ends <= source.len()
            && lowered[at..ends] == wanted[..]
            && (at == 0 || !source[at - 1].is_alphanumeric())
            && (ends == source.len() || !source[ends].is_alphanumeric());
        if whole {
            out.push_str(to);
            at = ends;
        } else {
            out.push(source[at]);
            at += 1;
        }
    }
    out
}

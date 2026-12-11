// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! Reading a saved page or the selected text aloud, sentence by sentence. A page keeps the sentence it stopped at.

use super::*;
use crate::read_aloud;
use crate::readable;
use crate::sync::saved::READ_INDEX;
use serde_json::Value;

const NO_VOICE: &str = "Reading aloud needs speech-dispatcher (spd-say)";

enum ReadEvent {
    Sentence(usize),
    Done,
    Failed(String),
}

/// What is being read, so that it can be stopped and its place kept.
pub(super) struct Reading {
    task: tokio::task::JoinHandle<()>,
    /// The sentence being spoken, or the next one when none is.
    place: Rc<Cell<usize>>,
    page: Option<String>,
}

impl AppContext {
    /// Whether the page with this id is being read.
    pub fn is_reading_page(&self, id: &str) -> bool {
        self.reading.borrow().as_ref().is_some_and(|reading| reading.page.as_deref() == Some(id))
    }

    pub fn is_reading(&self) -> bool {
        self.reading.borrow().is_some()
    }

    /// Reads a page from the sentence it stopped at.
    pub fn read_page_aloud(&self, id: &str) {
        let Some(stored) = self.saved_record(id) else {
            return;
        };
        let Some(text) = self.saved_page_text(id).filter(|text| !text.trim().is_empty()) else {
            self.tell("The text of this page is not on this computer");
            return;
        };
        self.start_reading(text, stored.record.read_index(), Some(id.to_string()));
    }

    /// The Read aloud command: stops what is being read, or reads the selected text.
    pub fn toggle_read_selection(&self) {
        if self.is_reading() {
            self.stop_reading();
            return;
        }
        let Some(display) = gtk4::gdk::Display::default() else {
            return;
        };
        let ctx = self.clone();
        display.primary_clipboard().read_text_async(gio::Cancellable::NONE, move |text| match text {
            Ok(Some(text)) if !text.trim().is_empty() => ctx.start_reading(text.to_string(), 0, None),
            _ => ctx.tell("Select some text first"),
        });
    }

    fn start_reading(&self, text: String, from: usize, page: Option<String>) {
        if !read_aloud::is_available() {
            self.tell(NO_VOICE);
            return;
        }
        self.stop_reading();
        let sentences = readable::sentences(&text);
        if sentences.is_empty() {
            return;
        }
        // A place past the end means the page was read to its end: start again.
        let count = sentences.len();
        let from = if from >= count { 0 } else { from };
        let place = Rc::new(Cell::new(from));
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let task = self.runtime.spawn(async move {
            for (index, range) in sentences.iter().enumerate().skip(from) {
                let _ = tx.send(ReadEvent::Sentence(index));
                if let Err(message) = read_aloud::speak(&text[range.clone()]).await {
                    let _ = tx.send(ReadEvent::Failed(message));
                    return;
                }
            }
            let _ = tx.send(ReadEvent::Done);
        });
        *self.reading.borrow_mut() = Some(Reading {
            task,
            place: place.clone(),
            page,
        });
        let ctx = self.clone();
        glib::spawn_future_local(async move {
            while let Some(event) = rx.recv().await {
                // A reading that was stopped may still have an event waiting; it must not end a newer one.
                let current = ctx.reading.borrow().as_ref().is_some_and(|reading| Rc::ptr_eq(&reading.place, &place));
                match event {
                    ReadEvent::Sentence(index) => place.set(index),
                    ReadEvent::Done if current => {
                        // Read to the end: the place is the sentence count, and the next reading starts at the top.
                        place.set(count);
                        ctx.end_reading();
                    }
                    ReadEvent::Failed(message) if current => {
                        ctx.tell(&message);
                        ctx.end_reading();
                    }
                    ReadEvent::Done | ReadEvent::Failed(_) => {}
                }
            }
        });
    }

    pub fn stop_reading(&self) {
        if let Some(reading) = self.reading.borrow().as_ref() {
            reading.task.abort();
        }
        self.end_reading();
    }

    /// Forgets what was being read and keeps the page's place.
    fn end_reading(&self) {
        let Some(reading) = self.reading.borrow_mut().take() else {
            return;
        };
        let Some(id) = reading.page else {
            return;
        };
        let Some(mut stored) = self.saved_record(&id) else {
            return;
        };
        stored.record.set(READ_INDEX, Value::from(reading.place.get()), now_millis());
        if let Err(err) = self.storage.borrow().save_record(&stored.record) {
            eprintln!("yank: could not keep the place in a page: {err}");
            return;
        }
        self.wake_sync();
    }
}

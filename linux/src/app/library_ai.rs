// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! Asking the agent the person chose about one item of Saved. The item goes to the agent only when the person
//! picks one of its questions on that item, and the answer sheet names the agent it was sent to.

use super::*;
use crate::agent_cli;
use crate::library_ai::{self, Request};
use crate::sync::saved::{KIND_NOTE, KIND_PAGE};

const SHEET_WIDTH: i32 = 480;
const SHEET_SPACING: i32 = 12;
const SHEET_MARGIN: i32 = 20;
const ANSWER_HEIGHT: i32 = 160;
const QUESTION_PROMPT: &str = "Ask about this";
const NOTHING_TO_ASK: &str = "Type a question first";

impl AppContext {
    /// The agent the person chose, when there is one, as a name for a menu.
    pub fn chosen_agent_title(&self) -> Option<&'static str> {
        agent_cli::chosen(&self.settings.borrow()).map(|(agent, _)| agent.title())
    }

    /// The text of an item the agent can read: a note's text or a page's text.
    fn saved_item_text(&self, id: &str) -> Option<(String, String)> {
        let stored = self.saved_record(id)?;
        let text = match stored.record.kind.as_str() {
            KIND_NOTE => stored.record.text(),
            KIND_PAGE => self.saved_page_text(id)?,
            _ => return None,
        };
        Some((stored.record.name(), text))
    }

    /// Sends one item with one request to the agent, and shows what it answers.
    pub fn ask_about_item(&self, id: &str, request: Request, parent: &gtk4::Widget) {
        let Some((agent, location)) = agent_cli::chosen(&self.settings.borrow()) else {
            self.tell("Choose your agent in Settings first");
            return;
        };
        let Some((name, text)) = self.saved_item_text(id) else {
            self.tell("There is no text to read");
            return;
        };
        let sheet = adw::Dialog::builder()
            .title(format!("Sent to {}", agent.title()))
            .content_width(SHEET_WIDTH)
            .build();
        let body = gtk4::Box::new(gtk4::Orientation::Vertical, SHEET_SPACING);
        body.set_margin_top(SHEET_MARGIN);
        body.set_margin_bottom(SHEET_MARGIN);
        body.set_margin_start(SHEET_MARGIN);
        body.set_margin_end(SHEET_MARGIN);

        let subject = gtk4::Label::new(Some(&name));
        subject.add_css_class("yank-row-secondary");
        subject.set_xalign(0.0);
        subject.set_ellipsize(gtk4::pango::EllipsizeMode::End);
        body.append(&subject);

        let spinner = gtk4::Spinner::new();
        spinner.start();
        body.append(&spinner);

        let answer = gtk4::Label::new(None);
        answer.set_wrap(true);
        answer.set_selectable(true);
        answer.set_xalign(0.0);
        answer.set_visible(false);
        let scroller = gtk4::ScrolledWindow::builder()
            .min_content_height(ANSWER_HEIGHT)
            .propagate_natural_height(true)
            .hscrollbar_policy(gtk4::PolicyType::Never)
            .child(&answer)
            .build();
        scroller.set_visible(false);
        body.append(&scroller);

        let buttons = gtk4::Box::new(gtk4::Orientation::Horizontal, SHEET_SPACING);
        buttons.set_halign(gtk4::Align::End);
        buttons.set_visible(false);
        body.append(&buttons);

        let wrapper = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
        wrapper.append(&adw::HeaderBar::new());
        wrapper.append(&body);
        sheet.set_child(Some(&wrapper));
        sheet.present(Some(parent));

        let ctx = self.clone();
        let id = id.to_string();
        let asked = request.clone();
        self.run_background(
            async move { library_ai::run(agent, &location, &name, &text, &request).await },
            move |outcome| {
                spinner.stop();
                spinner.set_visible(false);
                scroller.set_visible(true);
                answer.set_visible(true);
                match outcome {
                    Ok(reply) => {
                        answer.set_text(reply.trim());
                        buttons.append(&answer_button(&ctx, &id, &asked, reply.trim(), &sheet));
                        buttons.set_visible(true);
                    }
                    Err(message) => {
                        answer.set_text(&message);
                        answer.add_css_class("yank-inline-error");
                    }
                }
            },
        );
    }

    /// Asks for a question to put to the agent about an item, then sends the item with it.
    pub fn ask_question_about_item(&self, id: &str, parent: &gtk4::Widget) {
        let sheet = adw::Dialog::builder()
            .title(QUESTION_PROMPT)
            .content_width(SHEET_WIDTH)
            .build();
        let wrapper = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
        let header = adw::HeaderBar::new();
        let send = gtk4::Button::with_label("Ask");
        send.add_css_class("suggested-action");
        header.pack_end(&send);
        wrapper.append(&header);
        let form = gtk4::Box::new(gtk4::Orientation::Vertical, SHEET_SPACING);
        form.set_margin_top(SHEET_SPACING);
        form.set_margin_bottom(SHEET_MARGIN);
        form.set_margin_start(SHEET_MARGIN);
        form.set_margin_end(SHEET_MARGIN);
        let group = adw::PreferencesGroup::new();
        let question = adw::EntryRow::builder().title("Question").build();
        group.add(&question);
        form.append(&group);
        wrapper.append(&form);
        sheet.set_child(Some(&wrapper));
        sheet.set_focus(Some(&question));
        {
            let send = send.clone();
            question.connect_entry_activated(move |_| send.emit_clicked());
        }
        let ctx = self.clone();
        let id = id.to_string();
        let parent_widget = parent.clone();
        let sheet_inner = sheet.clone();
        send.connect_clicked(move |_| {
            let text = question.text().trim().to_string();
            if text.is_empty() {
                ctx.tell(NOTHING_TO_ASK);
                return;
            }
            sheet_inner.close();
            ctx.ask_about_item(&id, Request::Ask(text), &parent_widget);
        });
        sheet.present(Some(parent));
    }
}

/// The one action that follows an answer: copy it, or for a group, move the item to it.
fn answer_button(ctx: &AppContext, id: &str, request: &Request, reply: &str, sheet: &adw::Dialog) -> gtk4::Button {
    let reply = reply.to_string();
    if let Request::SuggestGroup(_) = request {
        let button = gtk4::Button::with_label(&format!("Move to {reply}"));
        button.add_css_class("suggested-action");
        let ctx = ctx.clone();
        let id = id.to_string();
        let sheet = sheet.clone();
        button.connect_clicked(move |_| {
            ctx.move_saved_to_group(&id, Some(&reply));
            sheet.close();
        });
        button
    } else {
        let button = gtk4::Button::with_label("Copy");
        let ctx = ctx.clone();
        button.connect_clicked(move |_| {
            let message = if ctx.clipboard.copy_text(&reply) { "Copied" } else { "Could not copy" };
            ctx.tell(message);
        });
        button
    }
}

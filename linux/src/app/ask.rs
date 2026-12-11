// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! Asking the agent the person chose, and showing its answer as a card in the panel.

use super::*;
use crate::agent_cli::{self, AgentCli, AgentLocation};
use crate::cards::{CARD_INSTRUCTIONS, Card};
use crate::meeting::{DAY_AND_MONTH, format_local};
use crate::sync::saved::KIND_MEETING;
use crate::ui::card_view::card_widget;
use crate::ui::library::{DetailActions, DetailView, TEXT_MARGIN, VIEW_HEIGHT};

const ASK_SPACING: i32 = 12;
/// The most characters of past meeting notes that go with a question.
const MAX_MEETING_CONTEXT_CHARS: usize = 60_000;
const INCLUDE_MEETINGS_TITLE: &str = "Include my meeting notes";
const INCLUDE_MEETINGS_SUBTITLE: &str = "Sends the summaries, decisions and to-dos of your meetings with the question";
const MEETINGS_INTRO: &str = "My meetings, newest first:";
const NO_TEXT: &str = "none";
const ASK_EMPTY: &str = "Type a question first";
const NO_AGENT_CHOSEN: &str = "Choose your agent in Settings first";

/// The parts of the Ask dialog that an answer works on.
#[derive(Clone)]
struct AskForm {
    question: adw::EntryRow,
    meetings: adw::SwitchRow,
    spinner: gtk4::Spinner,
    result: gtk4::Box,
}

impl AppContext {
    /// Chooses the agent Yank may ask, or none. False when its command is not on this computer.
    pub async fn choose_agent(&self, agent: Option<AgentCli>) -> bool {
        let Some(agent) = agent else {
            self.update_settings(|settings| settings.ai_agent.clear());
            return true;
        };
        let remembered = self.agent_location(false).await;
        let found = match remembered {
            Some(location) if location.executable(agent).is_some() => true,
            // A command installed since the last look is found by looking again.
            _ => self
                .agent_location(true)
                .await
                .is_some_and(|location| location.executable(agent).is_some()),
        };
        if found {
            self.update_settings(|settings| settings.ai_agent = agent.program().to_string());
        }
        found
    }

    /// Opens the panel on the Ask view.
    pub(super) fn open_ask(&self) {
        if let Some(panel) = self.panel.borrow().as_ref() {
            panel.open_ask();
        }
    }

    /// The Ask view of the panel: a question for the agent the person chose, and its answer as a card. `None` when
    /// no agent is chosen.
    pub fn ask_view(&self, actions: &DetailActions) -> Option<DetailView> {
        let Some((agent, location)) = agent_cli::chosen(&self.settings.borrow()) else {
            self.tell(NO_AGENT_CHOSEN);
            return None;
        };
        let widget = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
        let top = gtk4::Box::new(gtk4::Orientation::Horizontal, ASK_SPACING);
        top.add_css_class("yank-detail-header");
        let back = gtk4::Button::from_icon_name("go-previous-symbolic");
        back.add_css_class("flat");
        back.set_tooltip_text(Some("Back"));
        back.update_property(&[gtk4::accessible::Property::Label("Back")]);
        {
            let back_action = actions.back.clone();
            back.connect_clicked(move |_| back_action());
        }
        top.append(&back);
        let title = gtk4::Label::new(Some(&format!("Ask {}", agent.title())));
        title.add_css_class("yank-detail-title");
        title.set_hexpand(true);
        title.set_xalign(0.0);
        top.append(&title);
        let ask_button = gtk4::Button::with_label("Ask");
        ask_button.add_css_class("suggested-action");
        ask_button.add_css_class("yank-primary-btn");
        top.append(&ask_button);
        widget.append(&top);

        let form = gtk4::Box::new(gtk4::Orientation::Vertical, ASK_SPACING);
        form.set_margin_top(ASK_SPACING);
        form.set_margin_bottom(TEXT_MARGIN);
        form.set_margin_start(TEXT_MARGIN);
        form.set_margin_end(TEXT_MARGIN);

        let group = adw::PreferencesGroup::new();
        let question = adw::EntryRow::builder().title("Question").build();
        group.add(&question);
        let meetings = adw::SwitchRow::builder()
            .title(INCLUDE_MEETINGS_TITLE)
            .subtitle(INCLUDE_MEETINGS_SUBTITLE)
            .visible(self.has_meetings())
            .build();
        group.add(&meetings);
        form.append(&group);

        let spinner = gtk4::Spinner::new();
        spinner.set_visible(false);
        form.append(&spinner);

        let result = gtk4::Box::new(gtk4::Orientation::Vertical, ASK_SPACING);
        let scroller = gtk4::ScrolledWindow::builder()
            .min_content_height(VIEW_HEIGHT)
            .max_content_height(VIEW_HEIGHT)
            .hscrollbar_policy(gtk4::PolicyType::Never)
            .child(&result)
            .build();
        form.append(&scroller);
        widget.append(&form);

        {
            let button = ask_button.clone();
            question.connect_entry_activated(move |_| button.emit_clicked());
        }
        let ctx = self.clone();
        let form = AskForm {
            question: question.clone(),
            meetings: meetings.clone(),
            spinner: spinner.clone(),
            result: result.clone(),
        };
        ask_button.connect_clicked(move |button| {
            let text = form.question.text().trim().to_string();
            clear(&form.result);
            if text.is_empty() {
                form.result.append(&error_label(ASK_EMPTY));
                return;
            }
            button.set_sensitive(false);
            form.spinner.set_visible(true);
            form.spinner.start();
            let request = if form.meetings.is_active() {
                format!("{text}\n\n{MEETINGS_INTRO}\n\n{}", ctx.meeting_notes_for_agent())
            } else {
                text
            };
            ctx.ask_agent(agent, location.clone(), request, form.clone(), button.clone());
        });

        Some(DetailView {
            widget,
            flush: Rc::new(|| {}),
            focus: question.upcast(),
        })
    }

    fn has_meetings(&self) -> bool {
        match self.storage.borrow().live_saved() {
            Ok(records) => records.iter().any(|record| record.kind == KIND_MEETING),
            Err(err) => {
                eprintln!("yank: could not read the meetings to ask about: {err}");
                false
            }
        }
    }

    /// The summary, decisions and to-dos of the past meetings, newest first, cut to what one request holds. Empty
    /// when there are no meetings.
    fn meeting_notes_for_agent(&self) -> String {
        let mut meetings: Vec<_> = match self.storage.borrow().live_saved() {
            Ok(records) => records.into_iter().filter(|record| record.kind == KIND_MEETING).collect(),
            Err(err) => {
                eprintln!("yank: could not read the meetings to ask about: {err}");
                return String::new();
            }
        };
        meetings.sort_by_key(|record| std::cmp::Reverse(record.meeting_began_ms()));
        let mut notes = String::new();
        for record in &meetings {
            let decisions = record.decisions();
            let todos: Vec<String> = record.todos().into_iter().map(|todo| todo.text).collect();
            let entry = format!(
                "{} ({})\nSummary: {}\nDecisions: {}\nTo-dos: {}\n\n",
                record.name(),
                format_local(record.meeting_began_ms(), DAY_AND_MONTH),
                Some(record.summary()).filter(|summary| !summary.is_empty()).unwrap_or_else(|| NO_TEXT.to_string()),
                if decisions.is_empty() { NO_TEXT.to_string() } else { decisions.join("; ") },
                if todos.is_empty() { NO_TEXT.to_string() } else { todos.join("; ") },
            );
            if notes.chars().count() + entry.chars().count() > MAX_MEETING_CONTEXT_CHARS {
                break;
            }
            notes.push_str(&entry);
        }
        notes
    }

    fn ask_agent(&self, agent: AgentCli, location: AgentLocation, text: String, form: AskForm, button: gtk4::Button) {
        let ctx = self.clone();
        let asked_at = Instant::now();
        self.run_background(
            async move { agent_cli::ask(agent, &location, CARD_INSTRUCTIONS, &text).await },
            move |outcome| {
                form.spinner.stop();
                form.spinner.set_visible(false);
                button.set_sensitive(true);
                match outcome {
                    Ok(answer) => {
                        let seconds = asked_at.elapsed().as_secs_f64().round().max(1.0) as u64;
                        let source = format!("{} on this computer · {seconds} s", agent.title());
                        let ctx_copy = ctx.clone();
                        let result_again = form.result.downgrade();
                        let question_again = form.question.downgrade();
                        let card = Card::from_answer(&answer);
                        form.result.append(&card_widget(
                            &card,
                            &source,
                            move |copied| {
                                let message = if ctx_copy.clipboard.copy_text(copied) {
                                    "Copied"
                                } else {
                                    "Could not copy"
                                };
                                ctx_copy.tell(message);
                            },
                            move || {
                                if let (Some(result), Some(question)) = (result_again.upgrade(), question_again.upgrade()) {
                                    clear(&result);
                                    question.grab_focus();
                                    question.select_region(0, -1);
                                }
                            },
                        ));
                    }
                    Err(message) => form.result.append(&error_label(&message)),
                }
            },
        );
    }
}

fn clear(container: &gtk4::Box) {
    while let Some(child) = container.first_child() {
        container.remove(&child);
    }
}

fn error_label(message: &str) -> gtk4::Label {
    let label = gtk4::Label::new(Some(message));
    label.add_css_class("yank-inline-error");
    label.set_xalign(0.0);
    label.set_wrap(true);
    label
}

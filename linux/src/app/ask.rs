// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! Asking the agent the person chose, and showing its answer as a card.

use super::*;
use crate::agent_cli::{self, AgentCli, AgentLocation};
use crate::cards::{CARD_INSTRUCTIONS, Card};
use crate::ui::card_view::card_widget;

const ASK_DIALOG_WIDTH: i32 = 520;
const ASK_RESULT_HEIGHT: i32 = 180;
const ASK_SPACING: i32 = 12;
const ASK_MARGIN: i32 = 20;
const ASK_EMPTY: &str = "Type a question first";
const NO_AGENT_CHOSEN: &str = "Choose your agent in Settings first";

/// The parts of the Ask dialog that an answer works on.
#[derive(Clone)]
struct AskForm {
    question: adw::EntryRow,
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

    pub(super) fn open_ask_dialog(&self) {
        let Some((agent, location)) = agent_cli::chosen(&self.settings.borrow()) else {
            self.tell(NO_AGENT_CHOSEN);
            return;
        };
        let dialog = adw::Dialog::builder()
            .title(format!("Ask {}", agent.title()))
            .content_width(ASK_DIALOG_WIDTH)
            .build();

        let wrapper = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
        let header = adw::HeaderBar::new();
        let ask_button = gtk4::Button::with_label("Ask");
        ask_button.add_css_class("suggested-action");
        header.pack_end(&ask_button);
        wrapper.append(&header);

        let form = gtk4::Box::new(gtk4::Orientation::Vertical, ASK_SPACING);
        form.set_margin_top(ASK_SPACING);
        form.set_margin_bottom(ASK_MARGIN);
        form.set_margin_start(ASK_MARGIN);
        form.set_margin_end(ASK_MARGIN);

        let group = adw::PreferencesGroup::new();
        let question = adw::EntryRow::builder().title("Question").build();
        group.add(&question);
        form.append(&group);

        let spinner = gtk4::Spinner::new();
        spinner.set_visible(false);
        form.append(&spinner);

        let result = gtk4::Box::new(gtk4::Orientation::Vertical, ASK_SPACING);
        let scroller = gtk4::ScrolledWindow::new();
        scroller.set_min_content_height(ASK_RESULT_HEIGHT);
        scroller.set_propagate_natural_height(true);
        scroller.set_child(Some(&result));
        form.append(&scroller);
        wrapper.append(&form);
        dialog.set_child(Some(&wrapper));
        dialog.set_focus(Some(&question));

        {
            let button = ask_button.clone();
            question.connect_entry_activated(move |_| button.emit_clicked());
        }
        let ctx = self.clone();
        let form = AskForm {
            question: question.clone(),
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
            ctx.ask_agent(agent, location.clone(), text, form.clone(), button.clone());
        });

        let parent = self.active_parent_widget();
        dialog.present(parent.as_ref());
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

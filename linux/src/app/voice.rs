// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! Talking to Yank: hold the Yank key and speak, and the text is typed where the cursor is. A paired phone can type
//! here too, when this computer allows it.

use super::*;
use crate::atspi;
use crate::lan;
use crate::provider::{self, Provider};
use crate::audio::{self, Recording, Source};
use crate::source_watch::ResolvedFocus;
use crate::speech::{self, ModelFile};
use crate::speech_text;
use crate::sync::crypto::KEY_SIZE;
use crate::sync::fields::{AppStyle, WritingStyle};
use crate::sync::notices::TYPE_TYPED_TEXT;
use crate::typing::Typist;
use std::sync::atomic::AtomicU64;
use std::sync::{Arc, Mutex};

/// How long the Yank key is held before it means "talk" and not "open the panel".
const HOLD_MILLIS: u64 = 300;
/// A dictation that runs this long ends by itself, in case the key's release never arrives.
const MAX_DICTATION_SECONDS: u64 = 120;
/// Shorter than this is a slip of the key, not speech.
const MIN_DICTATION_SAMPLES: usize = audio::SAMPLE_RATE as usize / 2;
const DICTATION_SOURCE: &str = "Dictation";
const LINUX_PLATFORM: &str = "linux";
const DEFAULT_STYLE: WritingStyle = WritingStyle::Formal;
const LISTENING: &str = "Listening";
const RELEASE_TO_INSERT: &str = "Release to insert";
const RUN_DICTATE_AGAIN: &str = "Run Dictate again to insert";
const NOTHING_HEARD: &str = "Nothing was heard";
const TOO_SHORT: &str = "Hold the key while you talk";
const DOWNLOAD_RESPONSE: &str = "download";
const CANCEL_RESPONSE: &str = "cancel";
const DOWNLOADING_MODEL: &str = "Downloading the speech model…";
const MODEL_READY: &str = "The speech model is ready";
const PROVIDER_FELL_BACK: &str = "Your provider could not be used, so this computer's speech model wrote the text";
const KEYRING_UNAVAILABLE: &str = "The keyring is not available, so the key is kept only until Yank closes";
const NO_DICTATION_YET: &str = "There is no dictation to paste yet";
/// A dictation pasted from its key waits for the keys to come up before it is typed, so that they do not mix.
const KEY_RELEASE_TYPE_DELAY_MS: u64 = 350;
const PASSWORD_FIELD: &str = "Text from your phone was not typed, because the cursor is in a password field";
const UNCHECKED_FIELD: &str = "Can't check this field. Paste instead.";
const UNCHECKED_FIELD_NOT_COPIED: &str = "Can't check this field, so the text from your phone was not typed";

struct ActiveDictation {
    recording: Recording,
    samples: Arc<Mutex<Vec<f32>>>,
}

/// What the Yank key is doing, and the typing the portal allowed.
#[derive(Default)]
pub(super) struct SpeechState {
    pressed: bool,
    started: bool,
    generation: u64,
    dictation: Option<ActiveDictation>,
    /// The identifiers of the app that had the focus when the key went down.
    focus: Vec<String>,
    last_text: Option<String>,
    /// The person said no to fetching the speech model, so holding the key stops asking until they run Dictate.
    declined_download: bool,
    typist: Option<Arc<Typist>>,
    pub(super) meeting: Option<super::meetings::ActiveMeeting>,
}

impl AppContext {
    /// Whether holding the Yank key can mean "talk": a model is here and recording works.
    fn dictation_ready(&self) -> bool {
        let model = speech::model_by_id(self.storage.borrow().synced_fields().speech_model().as_deref());
        audio::is_available() && (self.speech_provider().is_some() || model.file.is_downloaded())
    }

    pub(super) fn speech_provider(&self) -> Option<Provider> {
        provider::configured(&self.settings.borrow())
    }

    /// Whether recording works but the speech model is not on this computer yet.
    fn model_missing(&self) -> bool {
        let model = speech::model_by_id(self.storage.borrow().synced_fields().speech_model().as_deref());
        audio::is_available() && self.speech_provider().is_none() && !model.file.is_downloaded()
    }

    /// Asks whether to fetch the speech model, with its size, and fetches it when the person agrees.
    pub(super) fn offer_model_download(&self) {
        let model = speech::model_by_id(self.storage.borrow().synced_fields().speech_model().as_deref());
        let file = model.file;
        let body = format!(
            "{} is {}. It is fetched once, then speech is turned into text on this computer.",
            model.title,
            speech::size_label(file.bytes)
        );
        let dialog = adw::AlertDialog::new(Some("Download the speech model?"), Some(&body));
        dialog.add_response(CANCEL_RESPONSE, "Not now");
        dialog.add_response(DOWNLOAD_RESPONSE, "Download");
        dialog.set_response_appearance(DOWNLOAD_RESPONSE, adw::ResponseAppearance::Suggested);
        dialog.set_default_response(Some(DOWNLOAD_RESPONSE));
        dialog.set_close_response(CANCEL_RESPONSE);
        let parent = self.active_parent_widget();
        let ctx = self.clone();
        glib::spawn_future_local(async move {
            let response = dialog.choose_future(parent.as_ref()).await;
            if response.as_str() != DOWNLOAD_RESPONSE {
                ctx.speech.borrow_mut().declined_download = true;
                return;
            }
            ctx.tell(DOWNLOADING_MODEL);
            let done = ctx.clone();
            ctx.download_speech_file(file, Arc::new(AtomicU64::new(0)), move |result| match result {
                Ok(()) => {
                    done.speech.borrow_mut().declined_download = false;
                    done.tell(MODEL_READY);
                }
                Err(message) => done.tell(&message),
            });
        });
    }

    /// The Yank key went down. A tap opens the panel when the key comes up; a hold talks, or offers the speech
    /// model when it is not here yet.
    pub fn panel_key_pressed(&self) {
        let offer_wanted = self.model_missing() && !self.speech.borrow().declined_download;
        if !self.dictation_ready() && !offer_wanted {
            self.toggle_panel();
            return;
        }
        let seen = {
            let mut state = self.speech.borrow_mut();
            if state.pressed {
                return;
            }
            state.pressed = true;
            state.started = false;
            state.generation += 1;
            state.generation
        };
        let ctx = self.clone();
        glib::timeout_add_local_once(Duration::from_millis(HOLD_MILLIS), move || {
            let held = {
                let state = ctx.speech.borrow();
                state.pressed && state.generation == seen
            };
            if !held {
                return;
            }
            if ctx.dictation_ready() {
                ctx.start_dictation(seen);
            } else {
                ctx.speech.borrow_mut().started = true;
                ctx.offer_model_download();
            }
        });
    }

    pub fn panel_key_released(&self) {
        let (was_pressed, started) = {
            let mut state = self.speech.borrow_mut();
            let was_pressed = state.pressed;
            state.pressed = false;
            (was_pressed, state.started)
        };
        if !was_pressed {
            return;
        }
        if started {
            self.finish_dictation();
        } else {
            self.toggle_panel();
        }
    }

    /// Starts dictating, or stops the dictation that is running, from a command and not from holding the key.
    pub fn toggle_dictation(&self) {
        if self.speech.borrow().dictation.is_some() {
            self.finish_dictation();
            return;
        }
        if !self.dictation_ready() {
            self.speech.borrow_mut().declined_download = false;
            self.offer_model_download();
            return;
        }
        let generation = {
            let mut state = self.speech.borrow_mut();
            state.generation += 1;
            state.generation
        };
        self.start_dictation(generation);
    }

    fn start_dictation(&self, generation: u64) {
        let samples = Arc::new(Mutex::new(Vec::<f32>::new()));
        let sink = samples.clone();
        let recording = Recording::start(Source::Microphone, move |piece| match sink.lock() {
            Ok(mut all) => all.extend_from_slice(piece),
            Err(_) => eprintln!("yank: the dictation buffer is gone"),
        });
        let recording = match recording {
            Ok(recording) => recording,
            Err(message) => {
                self.speech.borrow_mut().pressed = false;
                self.tell(&message);
                return;
            }
        };
        {
            let mut state = self.speech.borrow_mut();
            state.started = true;
            state.focus.clear();
            state.dictation = Some(ActiveDictation { recording, samples });
        }
        self.show_listening();
        let watch = self.clipboard.focus_watch();
        let ctx = self.clone();
        self.run_background(
            async move { tokio::task::spawn_blocking(move || watch.resolve_for_capture()).await },
            move |focus| {
                if let Ok(ResolvedFocus::Identified(identity)) = focus {
                    ctx.speech.borrow_mut().focus = identity.identifiers;
                }
            },
        );
        let ctx = self.clone();
        glib::timeout_add_local_once(Duration::from_secs(MAX_DICTATION_SECONDS), move || {
            let still = {
                let state = ctx.speech.borrow();
                state.started && state.generation == generation
            };
            if still {
                ctx.speech.borrow_mut().pressed = false;
                ctx.finish_dictation();
            }
        });
    }

    /// Tells the person the microphone is listening and how to end it. It is a notification, not a window, so the
    /// program the words are typed into keeps the keyboard.
    fn show_listening(&self) {
        let key_held = self.speech.borrow().pressed;
        let note = gio::Notification::new(LISTENING);
        note.set_body(Some(if key_held { RELEASE_TO_INSERT } else { RUN_DICTATE_AGAIN }));
        self.app.send_notification(Some(RESULT_NOTIFICATION_ID), &note);
    }

    fn finish_dictation(&self) {
        if self.speech.borrow().dictation.is_some()
            && self.speech_provider().is_some()
            && provider::key_pending()
            && !speech::model_by_id(self.storage.borrow().synced_fields().speech_model().as_deref()).file.is_downloaded()
        {
            self.tell(provider::KEY_NOT_LOADED);
            return;
        }
        let (active, focus) = {
            let mut state = self.speech.borrow_mut();
            state.started = false;
            (state.dictation.take(), std::mem::take(&mut state.focus))
        };
        let Some(active) = active else {
            return;
        };
        self.app.withdraw_notification(RESULT_NOTIFICATION_ID);
        active.recording.stop();
        let pcm = match active.samples.lock() {
            Ok(mut all) => std::mem::take(&mut *all),
            Err(_) => Vec::new(),
        };
        if pcm.len() < MIN_DICTATION_SAMPLES {
            self.tell(TOO_SHORT);
            return;
        }
        let fields = self.storage.borrow().synced_fields();
        let model = speech::model_by_id(fields.speech_model().as_deref());
        let language = fields.speech_language();
        let english = model.writes_english(language.as_deref());
        let vocabulary = fields.vocabulary();
        let replacements = fields.replacements();
        let style = style_for(&fields.app_styles(), &focus);
        let mut provider = self.speech_provider();
        let key_pending = provider.is_some() && provider::key_pending();
        if key_pending {
            provider = None;
        }
        let ctx = self.clone();
        self.run_background(
            async move {
                tokio::task::spawn_blocking(move || {
                    let request = speech::Request {
                        model,
                        language: language.as_deref(),
                        vocabulary: &vocabulary,
                        provider: provider.as_ref(),
                    };
                    let heard = speech::transcribe_preferring_provider(&request, &pcm)?;
                    Ok::<(String, bool), String>((
                        speech_text::replace(&speech_text::clean(&heard.text, style, english), &replacements),
                        heard.fell_back,
                    ))
                })
                .await
                .unwrap_or_else(|err| {
                    eprintln!("yank: the speech task failed: {err}");
                    Err("Could not turn the speech into text".to_string())
                })
            },
            move |outcome| match outcome {
                Ok((text, _)) if text.is_empty() => ctx.tell(NOTHING_HEARD),
                Ok((text, fell_back)) => {
                    if (fell_back || key_pending) && speech::take_fallback_notice() {
                        ctx.tell(PROVIDER_FELL_BACK);
                    }
                    ctx.keep_and_type(text);
                }
                Err(message) => ctx.tell(&message),
            },
        );
    }

    /// Keeps a dictation as a clip, remembers it for "paste last", and types it.
    fn keep_and_type(&self, text: String) {
        let device_name = self.settings.borrow().device_name.clone();
        let clip = ClipItem::new_text(text.clone(), Some(DICTATION_SOURCE.to_string()), device_name);
        if let Err(err) = self.storage.borrow().upsert_clip(&clip) {
            eprintln!("yank: could not keep a dictation: {err}");
        } else {
            self.wake_sync();
            self.refresh_clip_history();
        }
        self.speech.borrow_mut().last_text = Some(text.clone());
        self.type_text(text);
    }

    /// Types the last dictation again.
    pub fn paste_last_dictation(&self) {
        let last = self.speech.borrow().last_text.clone();
        let Some(text) = last else {
            self.tell(NO_DICTATION_YET);
            return;
        };
        if self.active_parent_widget().is_some() {
            self.type_text(text);
            return;
        }
        let ctx = self.clone();
        glib::timeout_add_local_once(Duration::from_millis(KEY_RELEASE_TYPE_DELAY_MS), move || ctx.type_text(text));
    }

    /// Types text where the cursor is. When this desktop will not let Yank type, the text is copied instead.
    pub(super) fn type_text(&self, text: String) {
        self.type_text_then(text, |_| {});
    }

    /// Like `type_text`, and tells `on_done` whether the text was typed.
    fn type_text_then<F: FnOnce(bool) + 'static>(&self, text: String, on_done: F) {
        let existing = self.speech.borrow().typist.clone();
        let token = self.settings.borrow().typing_restore_token.clone();
        let ctx = self.clone();
        let fallback = text.clone();
        self.run_background(type_with(existing, token, text), move |outcome| match outcome {
            Ok((typist, new_token)) => {
                ctx.speech.borrow_mut().typist = Some(typist);
                if let Some(token) = new_token {
                    ctx.update_settings(|settings| settings.typing_restore_token = token);
                }
                on_done(true);
            }
            Err(message) => {
                ctx.speech.borrow_mut().typist = None;
                let copied = ctx.clipboard.copy_text(&fallback);
                ctx.tell(&if copied {
                    format!("{message}. The text is copied.")
                } else {
                    message
                });
                on_done(false);
            }
        });
    }

    /// Types what paired phones sent here, when this computer lets them. Run after each sync. When it does not,
    /// the text is deleted as it arrives, so nothing of it stays on this computer.
    pub fn deliver_typed_text(&self) {
        let (allowed, device) = {
            let settings = self.settings.borrow();
            (settings.phones_may_type, settings.device_id_hex.clone())
        };
        let now = now_millis();
        let mut mine: Vec<_> = match self.storage.borrow().live_notices() {
            Ok(notices) => notices
                .into_iter()
                .filter(|notice| notice.type_name == TYPE_TYPED_TEXT && notice.is_addressed_to(&device))
                .collect(),
            Err(err) => {
                eprintln!("yank: could not read the notices: {err}");
                return;
            }
        };
        if allowed {
            mine.retain(|notice| notice.is_fresh_typed_text(now));
        }
        if mine.is_empty() {
            return;
        }
        mine.sort_by_key(|notice| notice.created_at_ms);
        let mut texts = Vec::new();
        for notice in &mine {
            if let Err(err) = self.storage.borrow().delete_notice(&notice.id, now) {
                eprintln!("yank: could not delete a notice: {err}");
                continue;
            }
            texts.extend(notice.text.as_deref().map(without_control_characters));
        }
        self.wake_sync();
        let text = texts.join(" ");
        if !allowed || text.trim().is_empty() {
            return;
        }
        let Some(key) = self.current_data_key() else {
            return;
        };
        self.type_phone_text(text, key, |_| {});
    }

    fn current_data_key(&self) -> Option<[u8; KEY_SIZE]> {
        self.sync_session.borrow().as_ref().map(|session| session.keys.data_key)
    }

    /// Whether phones may type here now, with the account key the text was opened under still the current one.
    fn phone_typing_allowed(&self, key: &[u8; KEY_SIZE]) -> bool {
        self.settings.borrow().phones_may_type && self.current_data_key().is_some_and(|current| current == *key)
    }

    /// Types text from a phone, after checking again that this is still allowed, and tells `on_done` whether it was
    /// typed.
    fn type_phone_text<F: FnOnce(bool) + 'static>(&self, text: String, key: [u8; KEY_SIZE], on_done: F) {
        let ctx = self.clone();
        self.run_background(atspi::focused_field(), move |field| {
            if !ctx.phone_typing_allowed(&key) {
                on_done(false);
                return;
            }
            match field {
                atspi::FocusedField::Other => ctx.type_text_then(text, on_done),
                atspi::FocusedField::Password => {
                    ctx.tell(PASSWORD_FIELD);
                    on_done(false);
                }
                atspi::FocusedField::Unknown => {
                    // Copied as a secret, so that it is neither kept as a clip nor shown to clipboard managers.
                    ctx.tell(if ctx.clipboard.copy_sensitive_text(&text) { UNCHECKED_FIELD } else { UNCHECKED_FIELD_NOT_COPIED });
                    on_done(false);
                }
            }
        });
    }

    /// Handles a notice that came over the home network. The phone gets its answer once the text is typed.
    fn accept_lan_notice(&self, arrival: lan::Arrival, key: [u8; KEY_SIZE]) {
        let lan::Arrival { notice, verdict } = arrival;
        let device = self.settings.borrow().device_id_hex.clone();
        let now = now_millis();
        if !self.phone_typing_allowed(&key)
            || notice.type_name != TYPE_TYPED_TEXT
            || !notice.is_addressed_to(&device)
            || !notice.is_fresh_typed_text(now)
        {
            send_verdict(verdict, false);
            return;
        }
        let known = self.storage.borrow().has_notice(&notice.id);
        match known {
            Ok(true) => {
                send_verdict(verdict, true);
                return;
            }
            Ok(false) => {}
            Err(err) => {
                eprintln!("yank: could not look up a notice from the home network: {err}");
                send_verdict(verdict, false);
                return;
            }
        }
        let text = notice.text.as_deref().map(without_control_characters).unwrap_or_default();
        let ctx = self.clone();
        let id = notice.id;
        let handled = move |typed: bool| {
            if typed && let Err(err) = ctx.storage.borrow().claim_notice(&id, now_millis()) {
                eprintln!("yank: could not note a notice from the home network: {err}");
            }
            send_verdict(verdict, typed);
        };
        if text.trim().is_empty() {
            handled(true);
            return;
        }
        self.type_phone_text(text, key, handled);
    }

    pub fn refresh_lan_service(&self) {
        *self.lan.borrow_mut() = None;
        let wanted = {
            let settings = self.settings.borrow();
            settings.phones_may_type && settings.sync_stopped.is_empty()
        };
        let session = self.sync_session.borrow().clone();
        let Some(session) = session.filter(|_| wanted) else {
            return;
        };
        let key = session.keys.data_key;
        let (service, mut arrivals) = lan::Service::start(&self.runtime, session);
        *self.lan.borrow_mut() = Some(service);
        let ctx = self.clone();
        glib::spawn_future_local(async move {
            while let Some(arrival) = arrivals.recv().await {
                ctx.accept_lan_notice(arrival, key);
            }
        });
    }

    /// Starts following which field has the keyboard, when phones may type here, so that the field is known when
    /// their text arrives. Run at start and when the setting is turned on.
    pub fn follow_focus_for_typing(&self) {
        if self.settings.borrow().phones_may_type {
            self.runtime.spawn(atspi::follow_focus());
        }
    }

    pub(super) fn load_provider_key(&self) {
        self.run_background(provider_key_loaded(), provider::apply_loaded_key);
    }

    pub fn save_provider_key<F: FnOnce(Option<&'static str>) + 'static>(&self, key: String, on_done: F) {
        let key = (!key.is_empty()).then_some(key);
        provider::set_key(key.clone());
        self.run_background(
            async move {
                match key {
                    Some(key) => secret_store::store_provider_key(&key).await,
                    None => secret_store::delete_provider_key().await,
                }
            },
            move |outcome| match outcome {
                Ok(()) => on_done(None),
                Err(err) => {
                    eprintln!("yank: could not keep the provider key: {err}");
                    on_done(Some(KEYRING_UNAVAILABLE));
                }
            },
        );
    }

    /// Fetches a speech model, or the one that tells speakers apart. `progress` counts the bytes so far.
    pub fn download_speech_file<F: FnOnce(Result<(), String>) + 'static>(
        &self,
        file: ModelFile,
        progress: Arc<AtomicU64>,
        on_done: F,
    ) {
        self.run_background(speech::download_model(file, progress), on_done);
    }
}

fn send_verdict(verdict: tokio::sync::oneshot::Sender<bool>, accepted: bool) {
    if verdict.send(accepted).is_err() {
        eprintln!("yank: the phone's answer came too late, so the home network did not use it");
    }
}

async fn provider_key_loaded() -> Option<String> {
    match secret_store::load_provider_key().await {
        Ok(key) => key,
        Err(err) => {
            eprintln!("yank: could not read the provider key: {err}");
            None
        }
    }
}

/// The text with every control character removed except tabs and line breaks, so that text from a phone can
/// not press keys on this computer.
fn without_control_characters(text: &str) -> String {
    text.chars().filter(|c| !c.is_control() || matches!(c, '\t' | '\n')).collect()
}

/// The writing style for the app that had the focus: the person's entry for it, or the default.
fn style_for(styles: &[AppStyle], focus: &[String]) -> WritingStyle {
    styles
        .iter()
        .find(|entry| {
            entry.platform.eq_ignore_ascii_case(LINUX_PLATFORM)
                && focus.iter().any(|id| id.eq_ignore_ascii_case(&entry.app))
        })
        .map_or(DEFAULT_STYLE, |entry| entry.style)
}

async fn type_with(
    existing: Option<Arc<Typist>>,
    token: String,
    text: String,
) -> Result<(Arc<Typist>, Option<String>), String> {
    let (typist, new_token) = match existing {
        Some(typist) => (typist, None),
        None => {
            let (typist, new_token) = Typist::open((!token.is_empty()).then_some(token.as_str())).await?;
            (Arc::new(typist), new_token.filter(|new| *new != token))
        }
    };
    typist.type_text(&text).await?;
    Ok((typist, new_token))
}

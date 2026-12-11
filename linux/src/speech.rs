// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! The one speech engine (transcribe.cpp, pinned in Cargo.toml): the models Yank offers, fetching them from their
//! publisher with a checked hash, and turning 16 kHz audio into text on this computer.

use crate::config::{data_dir, ensure_private_dir};
use crate::provider::{self, Provider};
use crate::sync::fields::VocabularyEntry;
use futures_util::StreamExt;
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use transcribe_cpp::{Feature, Model, ParakeetVocabularyOptions, RunExtension, RunOptions, VadOptions};

const MODELS_DIRECTORY: &str = "speech-models";
const PARTIAL_EXTENSION: &str = "part";
/// The length of a model's sha256 written in hex, as it appears in a partial file's name.
const SHA256_HEX_LENGTH: usize = 64;
/// How much of a partial file is read at a time to hash it.
const PARTIAL_READ_BYTES: usize = 64 * 1024;
const HUB: &str = "https://huggingface.co";
/// Audio shorter than this has nothing to transcribe.
const MIN_SAMPLES: usize = 4_000;

/// The one table of models, shared by every platform (docs/speech-models.json).
const TABLE_JSON: &str = include_str!("../../docs/speech-models.json");
const ROLE_DIARIZE: &str = "diarize";
const FAMILY_PARAKEET: &str = "parakeet";
const MULTILINGUAL: &str = "multilingual";
const ENGLISH: &str = "en";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Family {
    Parakeet,
    Other,
}

/// A file the publisher hosts at one fixed revision, with the hash it must have.
#[derive(Debug, Clone, Copy)]
pub struct ModelFile {
    pub repository: &'static str,
    pub revision: &'static str,
    pub file: &'static str,
    /// The name it has in the models folder.
    local_name: &'static str,
    pub bytes: u64,
    pub sha256: &'static str,
}

impl ModelFile {
    fn url(&self) -> String {
        format!("{HUB}/{}/resolve/{}/{}", self.repository, self.revision, self.file)
    }

    pub fn path(&self) -> PathBuf {
        data_dir().join(MODELS_DIRECTORY).join(self.local_name)
    }

    /// Where an unfinished download is kept. The model's hash is in the name, so a changed catalogue never goes on
    /// from bytes of another version.
    fn partial_path(&self) -> PathBuf {
        data_dir().join(MODELS_DIRECTORY).join(format!("{}.{}.{PARTIAL_EXTENSION}", self.local_name, self.sha256))
    }

    /// Where an earlier version kept an unfinished download, without the hash in the name.
    fn legacy_partial_path(&self) -> PathBuf {
        data_dir().join(MODELS_DIRECTORY).join(format!("{}.{PARTIAL_EXTENSION}", self.local_name))
    }

    pub fn is_downloaded(&self) -> bool {
        self.path().is_file()
    }
}

/// A speech model the person can choose. `id` is what syncs as `speechModel`.
#[derive(Debug, Clone, Copy)]
pub struct SpeechModel {
    pub id: &'static str,
    pub title: &'static str,
    pub detail: &'static str,
    pub family: Family,
    pub file: ModelFile,
    /// The one language the model speaks, when it speaks only one.
    only_language: Option<&'static str>,
}

impl SpeechModel {
    /// The language to tell the engine: the model's only language when it has just one, whatever was chosen, and
    /// otherwise the chosen one. `None` lets the engine pick.
    pub fn language_for(&self, chosen: Option<&str>) -> Option<String> {
        self.only_language.map(str::to_string).or_else(|| chosen.map(str::to_string))
    }

    /// Whether the speech this model writes down is English. With no language chosen, a model that speaks several
    /// languages may have heard any of them, so it does not count.
    pub fn writes_english(&self, chosen: Option<&str>) -> bool {
        self.language_for(chosen)
            .is_some_and(|tag| tag == ENGLISH || tag.strip_prefix(ENGLISH).is_some_and(|rest| rest.starts_with('-')))
    }
}

#[derive(Deserialize)]
#[serde(untagged)]
enum Languages {
    Named(String),
    List(Vec<String>),
}

/// Where a file is hosted and what it must be.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Source {
    repository: String,
    revision: String,
    file: String,
    #[serde(default)]
    stored_as: Option<String>,
    bytes: u64,
    sha256: String,
}

#[derive(Deserialize)]
struct Entry {
    id: String,
    name: String,
    family: String,
    #[serde(default)]
    role: Option<String>,
    languages: Languages,
    desktop: bool,
    #[serde(flatten)]
    source: Source,
}

#[derive(Deserialize)]
struct Defaults {
    desktop: String,
    diarize: String,
}

#[derive(Deserialize)]
struct Table {
    models: Vec<Entry>,
    companions: Vec<Source>,
    defaults: Defaults,
}

struct Catalogue {
    models: Vec<SpeechModel>,
    default: SpeechModel,
    diarizer: ModelFile,
    detector: ModelFile,
}

/// The table is part of the program and lives as long as it, so its text is leaked once.
fn leak(text: String) -> &'static str {
    Box::leak(text.into_boxed_str())
}

fn file_of(source: &Source) -> ModelFile {
    ModelFile {
        repository: leak(source.repository.clone()),
        revision: leak(source.revision.clone()),
        file: leak(source.file.clone()),
        local_name: leak(source.stored_as.clone().unwrap_or_else(|| source.file.clone())),
        bytes: source.bytes,
        sha256: leak(source.sha256.clone()),
    }
}

fn detail_of(languages: &Languages) -> String {
    match languages {
        Languages::Named(name) if name == MULTILINGUAL => "Many languages".to_string(),
        Languages::Named(name) => name.clone(),
        Languages::List(tags) => match tags.as_slice() {
            [only] => language_name(only).map_or_else(|| format!("{only} only"), |name| format!("{name} only")),
            many => format!("{} languages", many.len()),
        },
    }
}

fn language_name(tag: &str) -> Option<&'static str> {
    LANGUAGES.iter().find(|(known, _)| *known == tag).map(|(_, name)| *name)
}

fn catalogue() -> &'static Catalogue {
    static CATALOGUE: OnceLock<Catalogue> = OnceLock::new();
    CATALOGUE.get_or_init(|| {
        let table: Table = serde_json::from_str(TABLE_JSON).expect("docs/speech-models.json is valid");
        let models: Vec<SpeechModel> = table
            .models
            .iter()
            .filter(|entry| entry.desktop && entry.role.is_none())
            .map(|entry| SpeechModel {
                id: leak(entry.id.clone()),
                title: leak(entry.name.clone()),
                detail: leak(detail_of(&entry.languages)),
                family: if entry.family == FAMILY_PARAKEET { Family::Parakeet } else { Family::Other },
                file: file_of(&entry.source),
                only_language: match &entry.languages {
                    Languages::List(tags) => match tags.as_slice() {
                        [only] => Some(leak(only.clone())),
                        _ => None,
                    },
                    Languages::Named(_) => None,
                },
            })
            .collect();
        let default = *models
            .iter()
            .find(|model| model.id == table.defaults.desktop)
            .expect("the default desktop model is in the table");
        let diarizer = table
            .models
            .iter()
            .find(|entry| entry.id == table.defaults.diarize && entry.role.as_deref() == Some(ROLE_DIARIZE))
            .map(|entry| file_of(&entry.source))
            .expect("the speaker-label model is in the table");
        let detector = table.companions.first().map(file_of).expect("the speech detector is in the table");
        Catalogue {
            models,
            default,
            diarizer,
            detector,
        }
    })
}

/// The models that turn speech into text on a computer.
pub fn models() -> &'static [SpeechModel] {
    &catalogue().models
}

/// Tells who spoke when in a meeting. Meetings use it when it is on this computer.
pub fn diarizer() -> ModelFile {
    catalogue().diarizer
}

/// The languages the picker offers: the tag the engine takes, and its name.
pub const LANGUAGES: [(&str, &str); 12] = [
    ("en", "English"),
    ("de", "German"),
    ("fr", "French"),
    ("es", "Spanish"),
    ("it", "Italian"),
    ("pt", "Portuguese"),
    ("nl", "Dutch"),
    ("pl", "Polish"),
    ("ru", "Russian"),
    ("uk", "Ukrainian"),
    ("tr", "Turkish"),
    ("ja", "Japanese"),
];

/// The model with this id, or the default when it is not one Yank offers.
pub fn model_by_id(id: Option<&str>) -> &'static SpeechModel {
    let catalogue = catalogue();
    catalogue.models.iter().find(|model| Some(model.id) == id).unwrap_or(&catalogue.default)
}

/// "740 MB"
pub fn size_label(bytes: u64) -> String {
    const MEGABYTE: u64 = 1_000_000;
    format!("{} MB", bytes.div_ceil(MEGABYTE))
}

/// Fetches a file into the models folder. `progress` counts the bytes written. The file appears under its own name
/// only once its size and hash are right. A download that broke off leaves what it got, and the next try goes on
/// from there.
pub async fn download(file: ModelFile, progress: Arc<AtomicU64>) -> Result<(), String> {
    let destination = file.path();
    let Some(folder) = destination.parent() else {
        return Err("Could not find the folder for the model".to_string());
    };
    ensure_private_dir(folder).map_err(|err| {
        eprintln!("yank: could not prepare the models folder: {err}");
        "Could not prepare the folder for the model".to_string()
    })?;
    remove_partial(&file.legacy_partial_path()).await;
    let partial = file.partial_path();
    remove_other_partials(folder, &file.local_name, &partial).await;
    match fetch(file, &partial, &progress).await {
        Ok(()) => tokio::fs::rename(&partial, &destination).await.map_err(|err| {
            eprintln!("yank: could not keep the model: {err}");
            "Could not keep the model".to_string()
        }),
        Err(failure) => {
            if !failure.keep_partial {
                remove_partial(&partial).await;
            }
            Err(failure.message)
        }
    }
}

/// Deletes an unfinished download, when there is one.
async fn remove_partial(partial: &std::path::Path) {
    if let Err(err) = tokio::fs::remove_file(partial).await
        && err.kind() != std::io::ErrorKind::NotFound
    {
        eprintln!("yank: could not remove a partial model: {err}");
    }
}

/// Removes unfinished downloads of the same model made for another version of it, which can never be resumed.
async fn remove_other_partials(folder: &std::path::Path, local_name: &str, keep: &std::path::Path) {
    let prefix = format!("{local_name}.");
    let suffix = format!(".{PARTIAL_EXTENSION}");
    let mut entries = match tokio::fs::read_dir(folder).await {
        Ok(entries) => entries,
        Err(err) => {
            eprintln!("yank: could not look for old partial models: {err}");
            return;
        }
    };
    loop {
        let entry = match entries.next_entry().await {
            Ok(Some(entry)) => entry,
            Ok(None) => return,
            Err(err) => {
                eprintln!("yank: could not look for old partial models: {err}");
                return;
            }
        };
        let path = entry.path();
        let name = entry.file_name();
        let Some(name) = name.to_str() else { continue };
        // Only `<model>.<sha256>.part`: another model's name can start with this one's.
        let is_this_model = name
            .strip_prefix(&prefix)
            .and_then(|rest| rest.strip_suffix(&suffix))
            .is_some_and(|hash| hash.len() == SHA256_HEX_LENGTH && hash.bytes().all(|byte| byte.is_ascii_hexdigit()));
        if is_this_model && path != keep {
            remove_partial(&path).await;
        }
    }
}

/// Fetches a speech model and, when it is not here yet, the speech detector that goes with every model.
pub async fn download_model(file: ModelFile, progress: Arc<AtomicU64>) -> Result<(), String> {
    download(file, progress).await?;
    let detector = catalogue().detector;
    if detector.is_downloaded() {
        return Ok(());
    }
    download(detector, Arc::new(AtomicU64::new(0))).await
}

/// Why a download stopped, and whether what it got so far is worth keeping for the next try.
struct FetchFailure {
    message: String,
    keep_partial: bool,
}

impl FetchFailure {
    /// The download stopped, and what it got is still good.
    fn interrupted(message: &str) -> Self {
        Self { message: message.to_string(), keep_partial: true }
    }

    /// What it got is wrong, so the next try starts again.
    fn spoiled(message: &str) -> Self {
        Self { message: message.to_string(), keep_partial: false }
    }
}

/// Feeds what an earlier try left in `partial` to `hasher` and returns how many bytes that was. A partial that is
/// longer than the model is thrown away.
async fn read_partial(partial: &std::path::Path, limit: u64, hasher: &mut Sha256) -> Result<u64, FetchFailure> {
    let mut existing = match tokio::fs::File::open(partial).await {
        Ok(existing) => existing,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(0),
        Err(err) => {
            eprintln!("yank: could not read the partial model: {err}");
            return Err(FetchFailure::spoiled("Could not read the part of the model that was fetched"));
        }
    };
    let mut buffer = vec![0u8; PARTIAL_READ_BYTES];
    let mut held: u64 = 0;
    loop {
        let read = existing.read(&mut buffer).await.map_err(|err| {
            eprintln!("yank: could not read the partial model: {err}");
            FetchFailure::spoiled("Could not read the part of the model that was fetched")
        })?;
        if read == 0 {
            break;
        }
        held += read as u64;
        if held > limit {
            return Err(FetchFailure::spoiled("The model is bigger than it should be"));
        }
        hasher.update(&buffer[..read]);
    }
    Ok(held)
}

async fn fetch(file: ModelFile, partial: &std::path::Path, progress: &AtomicU64) -> Result<(), FetchFailure> {
    let mut hasher = Sha256::new();
    let mut written = read_partial(partial, file.bytes, &mut hasher).await?;
    progress.store(written, Ordering::Relaxed);
    if written < file.bytes {
        let mut request = reqwest::Client::new().get(file.url());
        if written > 0 {
            request = request.header(reqwest::header::RANGE, format!("bytes={written}-"));
        }
        let response = request.send().await.map_err(|err| {
            eprintln!("yank: could not reach the model's host: {err}");
            FetchFailure::interrupted("Could not reach the model's host")
        })?;
        let status = response.status();
        if status == reqwest::StatusCode::RANGE_NOT_SATISFIABLE {
            return Err(FetchFailure::spoiled("The model's host could not go on from where the download stopped"));
        }
        if !status.is_success() {
            eprintln!("yank: the model's host answered {status}");
            return Err(FetchFailure::interrupted("The model's host did not give the model"));
        }
        let resuming = status == reqwest::StatusCode::PARTIAL_CONTENT && written > 0;
        if !resuming {
            hasher = Sha256::new();
            written = 0;
            progress.store(0, Ordering::Relaxed);
        }
        let mut out = tokio::fs::OpenOptions::new()
            .write(true)
            .create(true)
            .append(resuming)
            .truncate(!resuming)
            .open(partial)
            .await
            .map_err(|err| {
                eprintln!("yank: could not start the model file: {err}");
                FetchFailure::interrupted("Could not write the model")
            })?;
        let mut stream = response.bytes_stream();
        while let Some(piece) = stream.next().await {
            let piece = piece.map_err(|err| {
                eprintln!("yank: the model download broke off: {err}");
                FetchFailure::interrupted("The download broke off")
            })?;
            written += piece.len() as u64;
            if written > file.bytes {
                return Err(FetchFailure::spoiled("The model is bigger than it should be"));
            }
            hasher.update(&piece);
            out.write_all(&piece).await.map_err(|err| {
                eprintln!("yank: could not write the model: {err}");
                FetchFailure::interrupted("Could not write the model")
            })?;
            progress.store(written, Ordering::Relaxed);
        }
        out.flush().await.map_err(|err| {
            eprintln!("yank: could not finish the model file: {err}");
            FetchFailure::interrupted("Could not write the model")
        })?;
    }
    if written != file.bytes {
        return Err(FetchFailure::interrupted("The download broke off"));
    }
    if hex::encode(hasher.finalize()) != file.sha256 {
        return Err(FetchFailure::spoiled("The model did not match its checksum"));
    }
    Ok(())
}

/// What a transcription needs besides the audio.
pub struct Request<'a> {
    pub model: &'static SpeechModel,
    /// A language tag, or `None` to let the engine pick.
    pub language: Option<&'a str>,
    pub vocabulary: &'a [VocabularyEntry],
    pub provider: Option<&'a Provider>,
}

pub struct Heard {
    pub text: String,
    pub fell_back: bool,
}

static FALLBACK_TOLD: AtomicBool = AtomicBool::new(false);

pub fn take_fallback_notice() -> bool {
    !FALLBACK_TOLD.swap(true, Ordering::SeqCst)
}

pub fn transcribe_preferring_provider(request: &Request, pcm: &[f32]) -> Result<Heard, String> {
    let Some(provider) = request.provider.filter(|_| provider::is_enabled()) else {
        return transcribe(request, pcm).map(|text| Heard { text, fell_back: false });
    };
    let Some(speech) = trim_to_speech(pcm)?.filter(|speech| speech.len() >= MIN_SAMPLES) else {
        return Ok(Heard { text: String::new(), fell_back: false });
    };
    match provider::transcribe(provider, request.language, request.vocabulary, speech) {
        Ok(text) => {
            FALLBACK_TOLD.store(false, Ordering::SeqCst);
            Ok(Heard { text, fell_back: false })
        }
        Err(message) if request.model.file.is_downloaded() => {
            eprintln!("yank: {message}; using the speech engine on this computer");
            transcribe(request, pcm).map(|text| Heard { text, fell_back: true })
        }
        Err(message) => Err(message),
    }
}

struct Loaded {
    id: &'static str,
    model: Model,
}

fn loaded() -> &'static Mutex<Option<Loaded>> {
    static LOADED: OnceLock<Mutex<Option<Loaded>>> = OnceLock::new();
    LOADED.get_or_init(|| Mutex::new(None))
}

fn detector_model() -> &'static Mutex<Option<Model>> {
    static DETECTOR: OnceLock<Mutex<Option<Model>>> = OnceLock::new();
    DETECTOR.get_or_init(|| Mutex::new(None))
}

/// The stretch of the audio from the first speech to the last, or `None` when nobody spoke. Without the detector
/// on this computer the audio is returned as it is.
fn trim_to_speech(pcm: &[f32]) -> Result<Option<&[f32]>, String> {
    let file = catalogue().detector;
    if !file.is_downloaded() {
        return Ok(Some(pcm));
    }
    let mut slot = detector_model().lock().map_err(|_| "The speech engine stopped".to_string())?;
    if slot.is_none() {
        *slot = Some(Model::load(file.path()).map_err(|err| {
            eprintln!("yank: could not load the speech detector: {err}");
            "Could not load the speech detector".to_string()
        })?);
    }
    let Some(model) = slot.as_ref() else {
        return Err("The speech engine stopped".to_string());
    };
    let mut session = model.vad_session().map_err(|err| {
        eprintln!("yank: could not start the speech detector: {err}");
        "Could not start the speech detector".to_string()
    })?;
    let result = session.run(pcm, &VadOptions::default()).map_err(|err| {
        eprintln!("yank: the speech detector could not read the audio: {err}");
        "Could not find the speech in the audio".to_string()
    })?;
    let (Some(first), Some(last)) = (result.segments.first(), result.segments.last()) else {
        return Ok(None);
    };
    let start = usize::try_from(first.start_sample).unwrap_or(0).min(pcm.len());
    let end = usize::try_from(last.end_sample).unwrap_or(pcm.len()).min(pcm.len());
    Ok(Some(&pcm[start..end.max(start)]))
}

/// Turns 16 kHz mono audio into text. Blocks until it is done, so run it off the UI thread.
pub fn transcribe(request: &Request, pcm: &[f32]) -> Result<String, String> {
    if pcm.len() < MIN_SAMPLES {
        return Ok(String::new());
    }
    let Some(pcm) = trim_to_speech(pcm)?.filter(|speech| speech.len() >= MIN_SAMPLES) else {
        return Ok(String::new());
    };
    let mut slot = loaded().lock().map_err(|_| "The speech engine stopped".to_string())?;
    if slot.as_ref().is_none_or(|current| current.id != request.model.id) {
        // Drop the old model first, so that two do not sit in memory at once.
        *slot = None;
        let path = request.model.file.path();
        let model = Model::load(&path).map_err(|err| {
            eprintln!("yank: could not load the speech model: {err}");
            "Could not load the speech model".to_string()
        })?;
        *slot = Some(Loaded {
            id: request.model.id,
            model,
        });
    }
    let Some(current) = slot.as_ref() else {
        return Err("The speech engine stopped".to_string());
    };
    let mut session = current.model.session().map_err(|err| {
        eprintln!("yank: could not start a speech session: {err}");
        "Could not start the speech engine".to_string()
    })?;
    let mut options = RunOptions::default();
    options.language = request.model.language_for(request.language);
    if current.model.supports(Feature::Vocabulary) && !request.vocabulary.is_empty() {
        options.vocabulary = request.vocabulary.iter().map(|entry| entry.term.clone()).collect();
        if request.model.family == Family::Parakeet {
            let mut rescoring = ParakeetVocabularyOptions::default();
            for (index, entry) in request.vocabulary.iter().enumerate() {
                for spelling in entry.sounds_like.iter().flatten() {
                    rescoring.sounds_like.push((index, spelling.clone()));
                }
            }
            if !rescoring.sounds_like.is_empty() {
                options.family = Some(RunExtension::ParakeetVocabulary(rescoring));
            }
        }
    }
    let transcript = session.run(pcm, &options).map_err(|err| {
        eprintln!("yank: the speech engine could not read the audio: {err}");
        "Could not turn the speech into text".to_string()
    })?;
    Ok(transcript.text.trim().to_string())
}

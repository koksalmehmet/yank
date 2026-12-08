// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! The one speech engine (transcribe.cpp, pinned in Cargo.toml): the models Yank offers, fetching them from their
//! publisher with a checked hash, and turning 16 kHz audio into text on this computer.

use crate::config::{data_dir, ensure_private_dir};
use crate::sync::fields::VocabularyEntry;
use futures_util::StreamExt;
use sha2::{Digest, Sha256};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use tokio::io::AsyncWriteExt;
use transcribe_cpp::{Feature, Model, ParakeetVocabularyOptions, RunExtension, RunOptions};

const MODELS_DIRECTORY: &str = "speech-models";
const PARTIAL_EXTENSION: &str = "part";
const HUB: &str = "https://huggingface.co";
/// Audio shorter than this has nothing to transcribe.
const MIN_SAMPLES: usize = 4_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Family {
    Parakeet,
    Whisper,
}

/// A file the publisher hosts at one fixed revision, with the hash it must have.
#[derive(Debug, Clone, Copy)]
pub struct ModelFile {
    pub repository: &'static str,
    pub revision: &'static str,
    pub file: &'static str,
    pub bytes: u64,
    pub sha256: &'static str,
}

impl ModelFile {
    fn url(&self) -> String {
        format!("{HUB}/{}/resolve/{}/{}", self.repository, self.revision, self.file)
    }

    pub fn path(&self) -> PathBuf {
        data_dir().join(MODELS_DIRECTORY).join(self.file)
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
}

pub static MODELS: [SpeechModel; 4] = [
    SpeechModel {
        id: "parakeet-tdt-0.6b-v3",
        title: "Accurate",
        detail: "25 European languages",
        family: Family::Parakeet,
        file: ModelFile {
            repository: "handy-computer/parakeet-tdt-0.6b-v3-gguf",
            revision: "d8d8c32cb2017c57e5307767343e97870f8a7f53",
            file: "parakeet-tdt-0.6b-v3-Q8_0.gguf",
            bytes: 739_508_576,
            sha256: "5859f77944efcd8eafa23a6350731960b2b55b2203df51f319665c807d802cc7",
        },
    },
    SpeechModel {
        id: "parakeet-tdt-0.6b-v2",
        title: "Accurate, English",
        detail: "English only",
        family: Family::Parakeet,
        file: ModelFile {
            repository: "handy-computer/parakeet-tdt-0.6b-v2-gguf",
            revision: "58239cf6d0ecb0af921e7936c1e5e0a8dba91dbb",
            file: "parakeet-tdt-0.6b-v2-Q8_0.gguf",
            bytes: 729_574_912,
            sha256: "f0d0e99cebb6d3b83f1f7069b82b5d3c2e39a54545b0da039cb4bafd9c4e5caa",
        },
    },
    SpeechModel {
        id: "whisper-small",
        title: "Balanced",
        detail: "About 99 languages",
        family: Family::Whisper,
        file: ModelFile {
            repository: "handy-computer/whisper-small-gguf",
            revision: "4afdc7942ecf1997f359deae48a63506b062eac4",
            file: "whisper-small-Q8_0.gguf",
            bytes: 269_751_136,
            sha256: "9b9c8811bbcc82a7766f0fb0925614bdacb0923b2cc630daeac17108b655b860",
        },
    },
    SpeechModel {
        id: "whisper-base",
        title: "Fast",
        detail: "About 99 languages, less exact",
        family: Family::Whisper,
        file: ModelFile {
            repository: "handy-computer/whisper-base-gguf",
            revision: "42fcd2077de47c36d779309e0e91b76ec620f56d",
            file: "whisper-base-Q8_0.gguf",
            bytes: 84_962_880,
            sha256: "81c069428bc8a24551a8169cf31cf09bcfd9d4cf50389ae281323c9aa9648c81",
        },
    },
];

/// The model a computer uses until the person chooses one.
pub static DEFAULT_MODEL: &SpeechModel = &MODELS[0];

/// Tells who spoke when in a meeting. Meetings use it when it is on this computer.
pub const DIARIZER: ModelFile = ModelFile {
    repository: "handy-computer/diar_streaming_sortformer_4spk-v2.1-gguf",
    revision: "60ebab3ef7cae9869be0abcde13360347e96ba03",
    file: "diar_streaming_sortformer_4spk-v2.1-Q8_0.gguf",
    bytes: 139_310_336,
    sha256: "a5dacdc650790266c7a362e54e6bf51952015487edaa606c4e11632bc32442a9",
};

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
    MODELS.iter().find(|model| Some(model.id) == id).unwrap_or(DEFAULT_MODEL)
}

/// "740 MB"
pub fn size_label(bytes: u64) -> String {
    const MEGABYTE: u64 = 1_000_000;
    format!("{} MB", bytes.div_ceil(MEGABYTE))
}

/// Fetches a file into the models folder. `progress` counts the bytes written. The file appears under its own name
/// only once its size and hash are right.
pub async fn download(file: ModelFile, progress: Arc<AtomicU64>) -> Result<(), String> {
    let destination = file.path();
    let Some(folder) = destination.parent() else {
        return Err("Could not find the folder for the model".to_string());
    };
    ensure_private_dir(folder).map_err(|err| {
        eprintln!("yank: could not prepare the models folder: {err}");
        "Could not prepare the folder for the model".to_string()
    })?;
    let partial = destination.with_extension(PARTIAL_EXTENSION);
    let result = fetch(file, &partial, &progress).await;
    match result {
        Ok(()) => tokio::fs::rename(&partial, &destination).await.map_err(|err| {
            eprintln!("yank: could not keep the model: {err}");
            "Could not keep the model".to_string()
        }),
        Err(message) => {
            if let Err(err) = tokio::fs::remove_file(&partial).await
                && err.kind() != std::io::ErrorKind::NotFound
            {
                eprintln!("yank: could not remove a partial model: {err}");
            }
            Err(message)
        }
    }
}

async fn fetch(file: ModelFile, partial: &std::path::Path, progress: &AtomicU64) -> Result<(), String> {
    let response = reqwest::get(file.url()).await.map_err(|err| {
        eprintln!("yank: could not reach the model's host: {err}");
        "Could not reach the model's host".to_string()
    })?;
    if !response.status().is_success() {
        eprintln!("yank: the model's host answered {}", response.status());
        return Err("The model's host did not give the model".to_string());
    }
    let mut out = tokio::fs::File::create(partial).await.map_err(|err| {
        eprintln!("yank: could not start the model file: {err}");
        "Could not write the model".to_string()
    })?;
    let mut hasher = Sha256::new();
    let mut written: u64 = 0;
    let mut stream = response.bytes_stream();
    while let Some(piece) = stream.next().await {
        let piece = piece.map_err(|err| {
            eprintln!("yank: the model download broke off: {err}");
            "The download broke off".to_string()
        })?;
        written += piece.len() as u64;
        if written > file.bytes {
            return Err("The model is bigger than it should be".to_string());
        }
        hasher.update(&piece);
        out.write_all(&piece).await.map_err(|err| {
            eprintln!("yank: could not write the model: {err}");
            "Could not write the model".to_string()
        })?;
        progress.store(written, Ordering::Relaxed);
    }
    out.flush().await.map_err(|err| {
        eprintln!("yank: could not finish the model file: {err}");
        "Could not write the model".to_string()
    })?;
    if written != file.bytes || hex::encode(hasher.finalize()) != file.sha256 {
        return Err("The model did not match its checksum".to_string());
    }
    Ok(())
}

/// What a transcription needs besides the audio.
pub struct Request<'a> {
    pub model: &'static SpeechModel,
    /// A language tag, or `None` to let the engine pick.
    pub language: Option<&'a str>,
    pub vocabulary: &'a [VocabularyEntry],
}

struct Loaded {
    id: &'static str,
    model: Model,
}

fn loaded() -> &'static Mutex<Option<Loaded>> {
    static LOADED: OnceLock<Mutex<Option<Loaded>>> = OnceLock::new();
    LOADED.get_or_init(|| Mutex::new(None))
}

/// Turns 16 kHz mono audio into text. Blocks until it is done, so run it off the UI thread.
pub fn transcribe(request: &Request, pcm: &[f32]) -> Result<String, String> {
    if pcm.len() < MIN_SAMPLES {
        return Ok(String::new());
    }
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
    options.language = request.language.map(str::to_string);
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

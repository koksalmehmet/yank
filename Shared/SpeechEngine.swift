// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation
import OSLog
import TranscribeCpp

let speechLog = Logger(subsystem: "com.thepatientzero.yank", category: "speech")

enum SpeechError: Error, Equatable {
    case noModel
    case modelFailed
    case tooShort
    case failed
    case unreadableAudio

    var message: String {
        switch self {
        case .noModel: "Add a speech model in Settings to dictate."
        case .modelFailed: "Yank couldn’t load the speech model."
        case .tooShort: "Nothing was said."
        case .failed: "Yank couldn’t write that down."
        case .unreadableAudio: "Yank couldn’t read that audio."
        }
    }
}

/// One stretch of speech, with the speaker (counted from 1) when the meeting model told them apart.
struct SpokenSegment: Equatable, Sendable {
    let speaker: Int?
    let startMs: Int64
    let endMs: Int64
    let text: String
}

struct SpokenText: Equatable, Sendable {
    let text: String
    let segments: [SpokenSegment]
}

/// Yank's one speech engine, transcribe.cpp pinned at the commit in `docs/transcribe-cpp/README.md`. Audio is
/// 16 kHz mono float32 (`SpeechResampler` and `SpeechAudio` make it), and nothing here touches the network.
/// One model of each kind stays loaded between runs. The models come from `store`.
actor SpeechEngine {
    static let sampleRate = 16_000
    private static let minimumSamples = sampleRate / 4

    private struct Loaded {
        let id: String
        let model: Model
        let session: Session?
    }

    private let store: SpeechModelStore
    private var speech: Loaded?
    private var speakers: Loaded?
    private var meetingStream: DiarizeStream?
    private var meetingTurns: [SpeakerSegment] = []

    init(store: SpeechModelStore) {
        self.store = store
    }

    /// Writes down what was said. `vocabulary` lists the person's own terms in priority order, each with the
    /// spellings the engine tends to write for it. `language` is a code such as "en", or nil to let the model
    /// decide.
    func transcribe(_ pcm: [Float], model id: String, language: String?, vocabulary: [SpeechVocabularyEntry])
        throws(SpeechError) -> SpokenText {
        guard pcm.count >= Self.minimumSamples else { throw .tooShort }
        let loaded = try load(id, role: .asr)
        guard let session = loaded.session else { throw .modelFailed }
        do {
            let transcript = try session.run(pcm, options: Self.runOptions(for: loaded.model, language: language,
                                                                          vocabulary: vocabulary))
            let segments = transcript.segments.map {
                SpokenSegment(speaker: $0.speakerId > 0 ? Int($0.speakerId) : nil, startMs: $0.t0Ms,
                              endMs: $0.t1Ms, text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            return SpokenText(text: transcript.text.trimmingCharacters(in: .whitespacesAndNewlines),
                              segments: segments)
        } catch {
            speechLog.error("The speech engine could not write a recording down.")
            throw .failed
        }
    }

    /// Writes down an audio file of any format the system can read.
    func transcribe(fileAt url: URL, model id: String, language: String?, vocabulary: [SpeechVocabularyEntry])
        throws(SpeechError) -> SpokenText {
        let pcm: [Float]
        do {
            pcm = try SpeechAudio.samples(from: url)
        } catch {
            throw .unreadableAudio
        }
        return try transcribe(pcm, model: id, language: language, vocabulary: vocabulary)
    }

    /// The terms, and the "sounds like" spellings for models that take them, as run options.
    private static func runOptions(for model: Model, language: String?, vocabulary: [SpeechVocabularyEntry])
        -> RunOptions {
        var options = RunOptions(timestamps: .segment, language: language)
        guard model.supports(.vocabulary), !vocabulary.isEmpty else { return options }
        options.vocabulary = vocabulary.map(\.term)
        var spellings: [String] = []
        var owners: [Int32] = []
        for (index, entry) in vocabulary.enumerated() {
            for spelling in entry.soundsLike ?? [] {
                spellings.append(spelling)
                owners.append(Int32(index))
            }
        }
        let extra = RunExtension.parakeetVocabulary(ParakeetVocabularyOptions(soundsLike: spellings, soundsLikeTerm: owners))
        if !spellings.isEmpty, model.accepts(extra) { options.family = extra }
        return options
    }

    /// Who spoke when, from a speaker model.
    func separateSpeakers(_ pcm: [Float], model id: String) throws(SpeechError) -> [SpokenSegment] {
        guard pcm.count >= Self.minimumSamples else { throw .tooShort }
        let loaded = try load(id, role: .diarize)
        do {
            let turns = try loaded.model.diarizeSession().run(pcm)
            return turns.map { SpokenSegment(speaker: $0.speakerId > 0 ? Int($0.speakerId) : nil, startMs: $0.t0Ms, endMs: $0.t1Ms, text: "") }
        } catch {
            speechLog.error("The speech engine could not tell speakers apart.")
            throw .failed
        }
    }

    // MARK: Meetings

    /// Starts a meeting. With a speaker model that takes live audio, each chunk comes back with who spoke.
    func beginMeeting(speakerModel id: String?) throws(SpeechError) {
        meetingStream = nil
        meetingTurns = []
        guard let id else { return }
        let loaded = try load(id, role: .diarize)
        guard loaded.model.diarizeInfo.supportsStreaming else { return }
        do {
            meetingStream = try loaded.model.diarizeSession().stream()
        } catch {
            speechLog.error("The speech engine could not start telling speakers apart.")
            throw .failed
        }
    }

    /// Writes down the next stretch of a meeting. `startMs` is where the chunk begins in the recording.
    func transcribeChunk(_ pcm: [Float], startMs: Int64, model id: String, language: String?, vocabulary: [SpeechVocabularyEntry])
        throws(SpeechError) -> [SpokenSegment] {
        if let meetingStream {
            do {
                meetingTurns = try meetingStream.feed(pcm).segments
            } catch {
                speechLog.error("The speech engine could not follow the speakers in a meeting.")
                throw .failed
            }
        }
        let spoken: SpokenText
        do throws(SpeechError) {
            spoken = try transcribe(pcm, model: id, language: language, vocabulary: vocabulary)
        } catch {
            if error == .tooShort { return [] }
            throw error
        }
        let durationMs = Int64(pcm.count) * 1_000 / Int64(Self.sampleRate)
        let pieces = spoken.segments.isEmpty && !spoken.text.isEmpty
            ? [SpokenSegment(speaker: nil, startMs: 0, endMs: durationMs, text: spoken.text)] : spoken.segments
        return pieces.filter { !$0.text.isEmpty }.map { piece in
            let start = startMs + piece.startMs
            let end = startMs + max(piece.endMs, piece.startMs)
            return SpokenSegment(speaker: speaker(from: start, to: end), startMs: start, endMs: end, text: piece.text)
        }
    }

    /// Ends the meeting and returns the final speaker turns, which are more exact than the ones heard live.
    func endMeeting() -> [SpokenSegment] {
        defer {
            meetingStream = nil
            meetingTurns = []
        }
        guard let meetingStream else { return [] }
        do {
            return try meetingStream.flush().segments.map {
                SpokenSegment(speaker: $0.speakerId > 0 ? Int($0.speakerId) : nil, startMs: $0.t0Ms, endMs: $0.t1Ms, text: "")
            }
        } catch {
            speechLog.error("The speech engine could not finish telling speakers apart.")
            return meetingTurns.map {
                SpokenSegment(speaker: $0.speakerId > 0 ? Int($0.speakerId) : nil, startMs: $0.t0Ms, endMs: $0.t1Ms, text: "")
            }
        }
    }

    /// The speaker whose turn overlaps the stretch the most.
    private func speaker(from start: Int64, to end: Int64) -> Int? {
        var best: (speaker: Int32, overlap: Int64)?
        for turn in meetingTurns where turn.speakerId > 0 {
            let overlap = min(end, turn.t1Ms) - max(start, turn.t0Ms)
            if overlap > (best?.overlap ?? 0) { best = (turn.speakerId, overlap) }
        }
        return best.map { Int($0.speaker) }
    }

    func unload() {
        speech = nil
        speakers = nil
        meetingStream = nil
        meetingTurns = []
    }

    private func load(_ id: String, role: Roles) throws(SpeechError) -> Loaded {
        let cached = role == .asr ? speech : speakers
        if let cached, cached.id == id { return cached }
        guard let url = store.url(for: id) else { throw .noModel }
        do {
            let model = try Model(path: url.path)
            guard model.roles.contains(role) else { throw SpeechError.modelFailed }
            let loaded = Loaded(id: id, model: model, session: role == .asr ? try model.session() : nil)
            if role == .asr { speech = loaded } else { speakers = loaded }
            return loaded
        } catch {
            speechLog.error("The speech engine could not load a model.")
            throw .modelFailed
        }
    }
}

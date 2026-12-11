// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import CTranscribe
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
    case providerFailed

    var message: String {
        switch self {
        case .noModel: "Add a speech model in Settings to dictate."
        case .modelFailed: "Yank couldn’t load the speech model."
        case .tooShort: "Nothing was said."
        case .failed: "Yank couldn’t write that down."
        case .unreadableAudio: "Yank couldn’t read that audio."
        case .providerFailed: "Yank couldn’t transcribe with your speech provider."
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

/// One speech-to-text model and its session, driven through transcribe.cpp's C API. The Swift package carries a
/// run's terms but not the "sounds like" spellings of `transcribe_parakeet_vocabulary_ext`, so a run is made
/// here, and every C string stays alive until `transcribe_run` returns.
private final class SpeechRecogniser {
    private let model: OpaquePointer
    private let session: OpaquePointer
    private let supportsVocabulary: Bool
    private let acceptsSoundsLike: Bool

    init(path: String) throws(SpeechError) {
        var loaded: OpaquePointer?
        guard transcribe_model_load_file(path, nil, &loaded) == TRANSCRIBE_OK, let loaded else { throw .modelFailed }
        var opened: OpaquePointer?
        guard transcribe_session_init(loaded, nil, &opened) == TRANSCRIBE_OK, let opened else {
            transcribe_model_free(loaded)
            throw .modelFailed
        }
        model = loaded
        session = opened
        supportsVocabulary = transcribe_model_supports(loaded, TRANSCRIBE_FEATURE_VOCABULARY)
        acceptsSoundsLike = transcribe_model_accepts_ext_kind(
            loaded, TRANSCRIBE_EXT_SLOT_RUN, TRANSCRIBE_EXT_KIND_PARAKEET_VOCABULARY
        )
    }

    deinit {
        transcribe_session_free(session)
        transcribe_model_free(model)
    }

    func run(_ pcm: [Float], language: String?, vocabulary: [SpeechVocabularyEntry]) throws(SpeechError) -> SpokenText {
        let terms = supportsVocabulary ? vocabulary.map(\.term) : []
        var spellings: [String] = []
        var owners: [Int32] = []
        if acceptsSoundsLike, supportsVocabulary {
            for (index, entry) in vocabulary.enumerated() {
                for spelling in entry.soundsLike ?? [] {
                    spellings.append(spelling)
                    owners.append(Int32(index))
                }
            }
        }
        guard !(terms + spellings + [language ?? ""]).contains(where: { $0.contains("\0") }) else { throw .failed }

        var params = transcribe_run_params()
        transcribe_run_params_init(&params)
        params.timestamps = TRANSCRIBE_TIMESTAMPS_SEGMENT
        let session = session
        let status: transcribe_status = Self.withOptionalCString(language) { languagePointer in
            params.language = languagePointer
            return Self.withCStrings(terms) { termPointers, termCount in
                params.vocabulary = termPointers
                params.n_vocabulary = termCount
                return Self.withCStrings(spellings) { spellingPointers, spellingCount in
                    var extra = transcribe_parakeet_vocabulary_ext()
                    transcribe_parakeet_vocabulary_ext_init(&extra)
                    extra.sounds_like = spellingPointers
                    extra.n_sounds_like = spellingCount
                    return owners.withUnsafeBufferPointer { ownerBuffer in
                        extra.sounds_like_term = ownerBuffer.baseAddress
                        return withUnsafePointer(to: &extra.ext) { extraPointer in
                            if spellingCount > 0 { params.family = extraPointer }
                            return pcm.withUnsafeBufferPointer {
                                transcribe_run(session, $0.baseAddress, Int32($0.count), &params)
                            }
                        }
                    }
                }
            }
        }
        guard status == TRANSCRIBE_OK else { throw .failed }
        return result()
    }

    private func result() -> SpokenText {
        let fullText: UnsafePointer<CChar>? = transcribe_full_text(session)
        var segments: [SpokenSegment] = []
        for index in 0..<Int(transcribe_n_segments(session)) {
            var row = transcribe_segment()
            transcribe_segment_init(&row)
            guard transcribe_get_segment(session, Int32(index), &row) == TRANSCRIBE_OK else { continue }
            let rowText: UnsafePointer<CChar>? = row.text
            segments.append(SpokenSegment(
                speaker: row.speaker_id > 0 ? Int(row.speaker_id) : nil, startMs: row.t0_ms, endMs: row.t1_ms,
                text: (rowText.map { String(cString: $0) } ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            ))
        }
        return SpokenText(text: (fullText.map { String(cString: $0) } ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                          segments: segments)
    }

    /// Runs `body` with NUL-terminated copies of `strings` (NULL when there are none), freed when it returns.
    private static func withCStrings<R>(
        _ strings: [String], _ body: (UnsafePointer<UnsafePointer<CChar>?>?, Int32) -> R
    ) -> R {
        if strings.isEmpty { return body(nil, 0) }
        let copies: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
        defer { copies.forEach { free($0) } }
        let pointers: [UnsafePointer<CChar>?] = copies.map { UnsafePointer($0) }
        return pointers.withUnsafeBufferPointer { body($0.baseAddress, Int32(strings.count)) }
    }

    private static func withOptionalCString<R>(_ string: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
        if let string { return string.withCString { body($0) } }
        return body(nil)
    }
}

/// The speech detector: finds where in a clip someone speaks, so the model is not given silence to write down.
private final class SpeechDetector {
    private let model: OpaquePointer
    private let session: OpaquePointer

    init(path: String) throws(SpeechError) {
        var loaded: OpaquePointer?
        guard transcribe_model_load_file(path, nil, &loaded) == TRANSCRIBE_OK, let loaded else { throw .modelFailed }
        var opened: OpaquePointer?
        guard transcribe_vad_session_init(loaded, nil, &opened) == TRANSCRIBE_OK, let opened else {
            transcribe_model_free(loaded)
            throw .modelFailed
        }
        model = loaded
        session = opened
    }

    deinit {
        transcribe_vad_session_free(session)
        transcribe_model_free(model)
    }

    /// The samples from the start of the first speech to the end of the last, or nil when nobody spoke.
    func speech(in pcm: [Float]) throws(SpeechError) -> Range<Int>? {
        var params = transcribe_vad_params()
        transcribe_vad_params_init(&params)
        let session = session
        let status = pcm.withUnsafeBufferPointer { transcribe_vad_run(session, $0.baseAddress, Int32($0.count), &params) }
        guard status == TRANSCRIBE_OK else { throw .failed }
        var result = transcribe_vad_result()
        transcribe_vad_result_init(&result)
        guard transcribe_vad_get_result(session, &result) == TRANSCRIBE_OK else { throw .failed }
        guard result.n_segments > 0 else { return nil }
        var first = transcribe_vad_segment()
        transcribe_vad_segment_init(&first)
        var last = transcribe_vad_segment()
        transcribe_vad_segment_init(&last)
        guard transcribe_vad_get_segment(session, 0, &first) == TRANSCRIBE_OK,
              transcribe_vad_get_segment(session, result.n_segments - 1, &last) == TRANSCRIBE_OK else { throw .failed }
        let start = min(max(0, Int(first.start_sample)), pcm.count)
        let end = min(max(start, Int(last.end_sample)), pcm.count)
        return start < end ? start..<end : nil
    }
}

/// Yank's one speech engine, transcribe.cpp pinned at the commit in `docs/transcribe-cpp/README.md`. Audio is
/// 16 kHz mono float32 (`SpeechResampler` and `SpeechAudio` make it), and nothing here touches the network.
/// One model of each kind stays loaded between runs. The models come from `store`.
actor SpeechEngine {
    static let sampleRate = 16_000
    static let minimumSamples = sampleRate / 4

    private let store: SpeechModelStore
    private var speech: (id: String, recogniser: SpeechRecogniser)?
    private var speakers: (id: String, model: Model)?
    private var detector: (path: String, detector: SpeechDetector)?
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
        let recogniser = try loadRecogniser(id)
        let (speech, offsetMs) = try speechOnly(pcm)
        do throws(SpeechError) {
            let spoken = try recogniser.run(speech, language: language, vocabulary: vocabulary)
            guard offsetMs > 0 else { return spoken }
            return SpokenText(text: spoken.text, segments: spoken.segments.map {
                SpokenSegment(speaker: $0.speaker, startMs: $0.startMs + offsetMs, endMs: $0.endMs + offsetMs, text: $0.text)
            })
        } catch {
            speechLog.error("The speech engine could not write a recording down.")
            throw error
        }
    }

    /// The part of the recording from the first speech to the last, and how far into it that starts. Without
    /// the speech detector on this device, or when it cannot run, the recording is used whole.
    private func speechOnly(_ pcm: [Float]) throws(SpeechError) -> (pcm: [Float], offsetMs: Int64) {
        guard let detector = loadDetector() else { return (pcm, 0) }
        let span: Range<Int>?
        do throws(SpeechError) {
            span = try detector.speech(in: pcm)
        } catch {
            speechLog.error("The speech detector could not read a recording.")
            return (pcm, 0)
        }
        guard let span, span.count >= Self.minimumSamples else { throw .tooShort }
        return (Array(pcm[span]), Int64(span.lowerBound) * 1_000 / Int64(Self.sampleRate))
    }

    private func loadDetector() -> SpeechDetector? {
        guard let url = store.detectorURL else { return nil }
        if let detector, detector.path == url.path { return detector.detector }
        do throws(SpeechError) {
            let loaded = try SpeechDetector(path: url.path)
            detector = (url.path, loaded)
            return loaded
        } catch {
            speechLog.error("The speech engine could not load the speech detector.")
            return nil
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

    /// Who spoke when, from a speaker model.
    func separateSpeakers(_ pcm: [Float], model id: String) throws(SpeechError) -> [SpokenSegment] {
        guard pcm.count >= Self.minimumSamples else { throw .tooShort }
        let model = try loadSpeakerModel(id)
        do {
            let turns = try model.diarizeSession().run(pcm)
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
        let model = try loadSpeakerModel(id)
        do {
            guard try model.diarizeInfo.supportsStreaming else { return }
            meetingStream = try model.diarizeSession().stream()
        } catch {
            speechLog.error("The speech engine could not start telling speakers apart.")
            throw .failed
        }
    }

    /// Writes down the next stretch of a meeting. `startMs` is where the chunk begins in the recording.
    func transcribeChunk(_ pcm: [Float], startMs: Int64, model id: String, language: String?, vocabulary: [SpeechVocabularyEntry])
        throws(SpeechError) -> [SpokenSegment] {
        try followMeetingSpeakers(pcm)
        let spoken: SpokenText
        do throws(SpeechError) {
            spoken = try transcribe(pcm, model: id, language: language, vocabulary: vocabulary)
        } catch {
            if error == .tooShort { return [] }
            throw error
        }
        return meetingSegments(spoken, sampleCount: pcm.count, startMs: startMs)
    }

    func followMeetingSpeakers(_ pcm: [Float]) throws(SpeechError) {
        guard let meetingStream else { return }
        do {
            meetingTurns = try meetingStream.feed(pcm).segments
        } catch {
            speechLog.error("The speech engine could not follow the speakers in a meeting.")
            throw .failed
        }
    }

    func meetingSegments(_ spoken: SpokenText, sampleCount: Int, startMs: Int64) -> [SpokenSegment] {
        let durationMs = Int64(sampleCount) * 1_000 / Int64(Self.sampleRate)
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
        detector = nil
        meetingStream = nil
        meetingTurns = []
    }

    private func loadRecogniser(_ id: String) throws(SpeechError) -> SpeechRecogniser {
        if let speech, speech.id == id { return speech.recogniser }
        guard let url = store.url(for: id) else { throw .noModel }
        do throws(SpeechError) {
            let recogniser = try SpeechRecogniser(path: url.path)
            speech = (id, recogniser)
            return recogniser
        } catch {
            speechLog.error("The speech engine could not load a model.")
            throw error
        }
    }

    private func loadSpeakerModel(_ id: String) throws(SpeechError) -> Model {
        if let speakers, speakers.id == id { return speakers.model }
        guard let url = store.url(for: id) else { throw .noModel }
        do {
            let model = try Model(path: url.path)
            guard model.roles.contains(.diarize) else { throw SpeechError.modelFailed }
            speakers = (id, model)
            return model
        } catch {
            speechLog.error("The speech engine could not load a model.")
            throw .modelFailed
        }
    }
}

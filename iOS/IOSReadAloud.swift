// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AVFoundation
import NaturalLanguage
import Observation
import OSLog

/// Reads a saved page aloud with the system voice, one sentence at a time, and reports the sentence it has
/// reached so the page can keep the place you stopped.
@MainActor
@Observable
final class IOSReadAloud: NSObject, AVSpeechSynthesizerDelegate {
    enum State: Equatable {
        case idle
        case speaking
        case paused
    }

    private static let reportEvery = 8
    private static let log = Logger(subsystem: "com.thepatientzero.yank", category: "read-aloud")

    private(set) var state: State = .idle
    /// The sentence being spoken, or the one reading will start from.
    private(set) var sentence = 0

    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private var indexes: [ObjectIdentifier: Int] = [:]
    @ObservationIgnored private var sentenceCount = 0
    @ObservationIgnored private var position: ((Int) -> Void)?
    /// Whether this reader set the audio session up, and so has to give it back.
    @ObservationIgnored private var ownsSession = false

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    /// Starts at sentence `start`, or at the top when the page was read to the end. `position` is told the
    /// sentence reached every few sentences, and when reading stops: the sentence count when it was read to the end.
    func play(_ sentences: [String], from start: Int, position: @escaping (Int) -> Void) {
        stop()
        guard !sentences.isEmpty else { return }
        // A meeting or dictation that has the microphone on keeps its own session, which can play sound too.
        let session = AVAudioSession.sharedInstance()
        if session.category != .playAndRecord {
            do {
                try session.setCategory(.playback, mode: .spokenAudio)
                try session.setActive(true)
                ownsSession = true
            } catch {
                Self.log.error("Could not start the audio session for reading aloud.")
                return
            }
        }
        self.position = position
        sentenceCount = sentences.count
        sentence = start < sentences.count ? max(0, start) : 0
        let voice = Self.voice(for: sentences)
        for index in sentence..<sentences.count {
            let utterance = AVSpeechUtterance(string: sentences[index])
            utterance.voice = voice
            indexes[ObjectIdentifier(utterance)] = index
            synthesizer.speak(utterance)
        }
        state = .speaking
    }

    func pause() {
        guard state == .speaking, synthesizer.pauseSpeaking(at: .word) else { return }
        state = .paused
        position?(sentence)
    }

    func resume() {
        guard state == .paused, synthesizer.continueSpeaking() else { return }
        state = .speaking
    }

    func stop() {
        guard state != .idle else { return }
        let reached = sentence
        state = .idle
        indexes = [:]
        synthesizer.stopSpeaking(at: .immediate)
        position?(reached)
        position = nil
        releaseSession()
    }

    /// Gives the audio session back, so music that was playing carries on.
    private func releaseSession() {
        guard ownsSession else { return }
        ownsSession = false
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            Self.log.error("Could not release the audio session after reading aloud.")
        }
    }

    private static func voice(for sentences: [String]) -> AVSpeechSynthesisVoice? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sentences.prefix(5).joined(separator: " "))
        return recognizer.dominantLanguage.flatMap { AVSpeechSynthesisVoice(language: $0.rawValue) }
    }

    private func started(_ key: ObjectIdentifier) {
        guard let index = indexes[key] else { return }
        sentence = index
        if index % Self.reportEvery == 0 { position?(index) }
    }

    private func finished(_ key: ObjectIdentifier) {
        guard let index = indexes.removeValue(forKey: key), index == sentenceCount - 1 else { return }
        state = .idle
        sentence = 0
        position?(sentenceCount)
        position = nil
        releaseSession()
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        let key = ObjectIdentifier(utterance)
        Task { @MainActor in self.started(key) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let key = ObjectIdentifier(utterance)
        Task { @MainActor in self.finished(key) }
    }
}

// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AVFoundation
import NaturalLanguage
import Observation

/// Reads text aloud with the system voice, one sentence at a time, and reports the sentence it has reached so a
/// saved page can keep the place you stopped.
@MainActor
@Observable
final class ReadAloud: NSObject, AVSpeechSynthesizerDelegate {
    enum State: Equatable {
        case idle
        case speaking
    }

    private static let reportEvery = 8
    private static let languageSampleSentences = 5

    private(set) var state: State = .idle
    /// The sentence being spoken.
    private(set) var sentence = 0

    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private var indexes: [ObjectIdentifier: Int] = [:]
    @ObservationIgnored private var sentenceCount = 0
    @ObservationIgnored private var position: (@MainActor (Int) -> Void)?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    /// Starts at sentence `start`, or at the top when that is past the end. `position` is told the sentence
    /// reached every few sentences, and when reading stops: the sentence count when it was read to the end.
    func play(_ sentences: [String], from start: Int, position: (@MainActor (Int) -> Void)? = nil) {
        stop()
        guard !sentences.isEmpty else { return }
        self.position = position
        sentenceCount = sentences.count
        sentence = start >= 0 && start < sentences.count ? start : 0
        let voice = Self.voice(for: sentences)
        for index in sentence..<sentences.count {
            let utterance = AVSpeechUtterance(string: sentences[index])
            utterance.voice = voice
            indexes[ObjectIdentifier(utterance)] = index
            synthesizer.speak(utterance)
        }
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
    }

    private static func voice(for sentences: [String]) -> AVSpeechSynthesisVoice? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sentences.prefix(languageSampleSentences).joined(separator: " "))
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

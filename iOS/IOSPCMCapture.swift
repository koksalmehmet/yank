// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AVFoundation

/// Collects what the microphone hears as 16 kHz mono float samples, the form the speech engine takes. It is
/// filled from the audio thread and read from the main one.
final class IOSPCMCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var resampler: SpeechResampler?
    private var samples: [Float] = []
    private var isRecording = false
    private var sink: (@Sendable ([Float]) -> Void)?
    private var latestLevel: Float = 0

    /// Turns the loudness of speech into the 0 to 1 range the keyboard draws.
    private static let levelGain: Float = 6

    /// How loud the last buffer was, 0 to 1.
    var level: Float {
        lock.lock()
        defer { lock.unlock() }
        return latestLevel
    }

    /// Turns on the microphone's input in `format`. False when the microphone gives a format Yank cannot convert.
    func prepare(input format: AVAudioFormat) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let resampler = SpeechResampler(from: format) else { return false }
        self.resampler = resampler
        return true
    }

    /// Starts collecting. With a `sink`, the samples go to it as they arrive and nothing is kept here, which is
    /// how a long recording stays out of memory. The sink runs on the audio thread, so it must be quick.
    func begin(sink: (@Sendable ([Float]) -> Void)? = nil) {
        lock.lock()
        samples = []
        self.sink = sink
        isRecording = true
        lock.unlock()
    }

    /// Stops collecting and returns what was heard.
    func end() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        isRecording = false
        sink = nil
        latestLevel = 0
        let heard = samples
        samples = []
        return heard
    }

    func discard() {
        _ = end()
    }

    /// Feeds this capture from the microphone's tap. The closure is made here, outside any actor, because it
    /// runs on the audio thread.
    func attach(to node: AVAudioInputNode, format: AVAudioFormat, frames: AVAudioFrameCount) {
        node.installTap(onBus: 0, bufferSize: frames, format: format) { [self] buffer, _ in
            consume(buffer)
        }
    }

    /// Called for every buffer the microphone delivers, on the audio thread.
    func consume(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard isRecording, let resampler else { return }
        let converted: [Float]
        do {
            converted = try resampler.convert(buffer)
        } catch {
            speechLog.error("The microphone gave audio Yank could not convert.")
            return
        }
        if !converted.isEmpty {
            let energy = converted.reduce(Float(0)) { $0 + $1 * $1 } / Float(converted.count)
            latestLevel = min(1, energy.squareRoot() * Self.levelGain)
        }
        if let sink {
            sink(converted)
        } else {
            samples.append(contentsOf: converted)
        }
    }
}

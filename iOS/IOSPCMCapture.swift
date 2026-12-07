// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AVFoundation

/// Collects what the microphone hears as 16 kHz mono float samples, the form the speech engine takes. It is
/// filled from the audio thread and read from the main one.
final class IOSPCMCapture: @unchecked Sendable {
    private final class InputOnce: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
        var used = false

        init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
    }

    private static let extraFrames: AVAudioFrameCount = 16

    private let lock = NSLock()
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(IOSSpeechEngine.sampleRate),
                                       channels: 1, interleaved: false)
    private var converter: AVAudioConverter?
    private var samples: [Float] = []
    private var isRecording = false

    /// Turns on the microphone's input in `format`. False when the microphone gives a format Yank cannot convert.
    func prepare(input format: AVAudioFormat) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let target, let converter = AVAudioConverter(from: format, to: target) else { return false }
        self.converter = converter
        return true
    }

    func begin() {
        lock.lock()
        samples = []
        isRecording = true
        lock.unlock()
    }

    /// Stops collecting and returns what was heard.
    func end() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        isRecording = false
        let heard = samples
        samples = []
        return heard
    }

    func discard() {
        _ = end()
    }

    /// Called for every buffer the microphone delivers, on the audio thread.
    func consume(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard isRecording, let converter, let target else { return }
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + Self.extraFrames
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        let input = InputOnce(buffer)
        var failure: NSError?
        let status = converter.convert(to: output, error: &failure) { _, inputStatus in
            if input.used {
                inputStatus.pointee = .noDataNow
                return nil
            }
            input.used = true
            inputStatus.pointee = .haveData
            return input.buffer
        }
        guard status != .error, failure == nil, let channel = output.floatChannelData?[0] else { return }
        samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
    }
}

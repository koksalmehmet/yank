// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AVFoundation

enum SpeechAudioError: Error, Equatable {
    case unsupportedFormat
    case conversionFailed
    case unreadable

    var message: String {
        switch self {
        case .unsupportedFormat: "Yank can’t convert this audio for the speech engine."
        case .conversionFailed: "Yank couldn’t convert the audio."
        case .unreadable: "Yank couldn’t read that audio file."
        }
    }
}

/// Turns audio of any format into what the speech engine takes: 16 kHz, one channel, float samples.
/// One resampler follows one stream, and it is not safe to call from two threads at once.
final class SpeechResampler {
    private final class InputOnce: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
        var used = false

        init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
    }

    private static let extraFrames: AVAudioFrameCount = 16

    private let converter: AVAudioConverter
    private let target: AVAudioFormat

    init?(from format: AVAudioFormat) {
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(SpeechEngine.sampleRate),
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: format, to: target) else { return nil }
        self.target = target
        self.converter = converter
    }

    func convert(_ buffer: AVAudioPCMBuffer) throws(SpeechAudioError) -> [Float] {
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + Self.extraFrames
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
            throw .conversionFailed
        }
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
        guard status != .error, failure == nil, let channel = output.floatChannelData?[0] else {
            throw .conversionFailed
        }
        return Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
    }
}

enum SpeechAudio {
    private static let frameChunk: AVAudioFrameCount = 65_536

    /// All of an audio file, as 16 kHz mono float samples.
    static func samples(from url: URL) throws(SpeechAudioError) -> [Float] {
        do {
            let file = try AVAudioFile(forReading: url)
            guard let resampler = SpeechResampler(from: file.processingFormat) else { throw SpeechAudioError.unsupportedFormat }
            var samples: [Float] = []
            while file.framePosition < file.length {
                guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frameChunk) else {
                    throw SpeechAudioError.conversionFailed
                }
                try file.read(into: buffer)
                samples.append(contentsOf: try resampler.convert(buffer))
            }
            return samples
        } catch let error as SpeechAudioError {
            throw error
        } catch {
            speechLog.error("Could not read an audio file for the speech engine.")
            throw .unreadable
        }
    }
}

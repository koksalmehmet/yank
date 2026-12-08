// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import AVFoundation
import os

/// Records the microphone as 16 kHz mono float samples, the form the speech engine takes.
/// It is not tied to an actor: the audio thread feeds it, and the main actor starts and stops it.
final class AudioCapture {
    enum Failure: Error {
        case noInput
        case cannotConvert
    }

    static let sampleRate: Double = 16_000
    private static let tapBufferFrames: AVAudioFrameCount = 4_096

    /// What the audio thread does with each buffer: convert it, keep it, and report how loud it was.
    private final class Tap: @unchecked Sendable {
        private static let levelGain: Float = 6

        private let converter: AVAudioConverter
        private let target: AVAudioFormat
        private let sourceRate: Double
        private let store: OSAllocatedUnfairLock<[Float]>
        private let level: @Sendable (Float) -> Void

        init(converter: AVAudioConverter, target: AVAudioFormat, sourceRate: Double,
             store: OSAllocatedUnfairLock<[Float]>, level: @escaping @Sendable (Float) -> Void) {
            self.converter = converter
            self.target = target
            self.sourceRate = sourceRate
            self.store = store
            self.level = level
        }

        func handle(_ buffer: AVAudioPCMBuffer) {
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * AudioCapture.sampleRate / sourceRate) + 1
            guard let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
            var supplied = false
            var failure: NSError?
            converter.convert(to: converted, error: &failure) { _, status in
                if supplied {
                    status.pointee = .noDataNow
                    return nil
                }
                supplied = true
                status.pointee = .haveData
                return buffer
            }
            guard failure == nil, let channel = converted.floatChannelData?[0] else { return }
            let chunk = Array(UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)))
            store.withLock { $0.append(contentsOf: chunk) }
            let energy = chunk.reduce(Float(0)) { $0 + $1 * $1 } / Float(max(chunk.count, 1))
            level(min(1, energy.squareRoot() * Self.levelGain))
        }
    }

    private let engine = AVAudioEngine()
    private let samples = OSAllocatedUnfairLock(initialState: [Float]())

    /// Starts listening. `level` is called from the audio thread with 0 to 1.
    func start(level: @escaping @Sendable (Float) -> Void) throws(Failure) {
        samples.withLock { $0.removeAll(keepingCapacity: true) }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw .noInput }
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Self.sampleRate, channels: 1,
                                         interleaved: false),
              let converter = AVAudioConverter(from: format, to: target) else { throw .cannotConvert }
        let tap = Tap(converter: converter, target: target, sourceRate: format.sampleRate, store: samples, level: level)
        input.installTap(onBus: 0, bufferSize: Self.tapBufferFrames, format: format) { buffer, _ in
            tap.handle(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw .noInput
        }
    }

    /// Everything heard since the last call, while listening goes on.
    func drain() -> [Float] {
        samples.withLock { taken in
            let heard = taken
            taken.removeAll(keepingCapacity: true)
            return heard
        }
    }

    /// Stops listening and returns everything heard since the last drain.
    func stop() -> [Float] {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        return drain()
    }

    static func requestAccess() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }
}

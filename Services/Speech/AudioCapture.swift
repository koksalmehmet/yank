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

    static let sampleRate = Double(SpeechEngine.sampleRate)
    private static let tapBufferFrames: AVAudioFrameCount = 4_096

    /// What the audio thread does with each buffer: convert it, keep it, and report how loud it was.
    private final class Tap: @unchecked Sendable {
        private static let levelGain: Float = 6

        private let resampler: SpeechResampler
        private let store: OSAllocatedUnfairLock<[Float]>
        private let level: @Sendable (Float) -> Void

        init(resampler: SpeechResampler, store: OSAllocatedUnfairLock<[Float]>, level: @escaping @Sendable (Float) -> Void) {
            self.resampler = resampler
            self.store = store
            self.level = level
        }

        func handle(_ buffer: AVAudioPCMBuffer) {
            let chunk: [Float]
            do {
                chunk = try resampler.convert(buffer)
            } catch {
                Log.app.warning("Could not convert a piece of the microphone.")
                return
            }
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
        guard let resampler = SpeechResampler(from: format) else { throw .cannotConvert }
        let tap = Tap(resampler: resampler, store: samples, level: level)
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
